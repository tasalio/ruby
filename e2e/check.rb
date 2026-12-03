# frozen_string_literal: true

# Asserts what an e2e app sent to the mock ingest: `ruby e2e/check.rb <app>`, with TASALIO_HOST pointing at it.
require "json"
require "net/http"

MOCK = ENV.fetch("TASALIO_HOST")

def requests = JSON.parse(Net::HTTP.get(URI("#{MOCK}/__requests")))
def bodies(path) = requests.select { |r| r["path"] == path }.map { |r| r["body"] }
def events = bodies("/v1/batch").flat_map { |b| b["batch"] || [] }
def errors = bodies("/v1/errors").flat_map { |b| b["errors"] || [] }
def kv(list) = (list || []).to_h { |a| [a["key"], a["value"].values.first] }

def logs
  bodies("/v1/logs").flat_map { |b| b["resourceLogs"].flat_map { |r| r["scopeLogs"].flat_map { |s| s["logRecords"].map { |l| l.merge("attributes" => kv(l["attributes"]), "resource" => kv(r.dig("resource", "attributes"))) } } } }
end

def spans
  bodies("/v1/traces").flat_map { |b| b["resourceSpans"].flat_map { |r| r["scopeSpans"].flat_map { |s| s["spans"].map { |x| x.merge("attributes" => kv(x["attributes"])) } } } }
end

def check_ins(token) = requests.select { |r| r["path"].start_with?("/v1/check-ins/#{token}") }
def error(text) = errors.find { |e| e.dig("exceptions", 0, "value").to_s.include?(text) }
def log(text) = logs.find { |l| l.dig("body", "stringValue").to_s.include?(text) }
def span(&block) = spans.find(&block)

# A run whose start and finish share one ?rid=.
def heartbeat?(token)
  runs = check_ins(token).group_by { |r| r["query"]["rid"] }
  runs.any? { |rid, rs| rid && rs.map { |r| r["path"] }.sort == ["/v1/check-ins/#{token}", "/v1/check-ins/#{token}/start"] }
end

COMMON = {
  "every ingest request carries the key in the header, never the query" => lambda {
    ingest = requests.select { |r| r["path"].match?(%r{\A/v1/(batch|errors|logs|traces)\z}) }
    !ingest.empty? && ingest.all? { |r| r["headers"]["x-tasalio-key"] == "tsl_sk_e2e" && !r["query"].key?("_k") }
  },
  "events and errors name the SDK" => lambda {
    (events + errors).all? { |x| x.dig("context", "$lib") == "tasalio-ruby" && x.dig("context", "$lib_version") }
  }
}.freeze

CHECKS = {
  "rails" => {
    "an event is tied to the Warden user and the browser's device and session" => lambda {
      events.any? { |e| e["name"] == "order_viewed" && e["user_id"] == "42" && e["device_id"] == "d-e2e" && e["session_id"] == "s-e2e" }
    },
    "a controller error arrives once, through Rails.error, with its route" => lambda {
      matches = errors.select { |e| e.dig("exceptions", 0, "value") == "boom from a controller" }
      e = matches.first
      matches.size == 1 && e.dig("mechanism", "type") == "framework" && e.dig("mechanism", "handled") == false &&
        e.dig("context", "$route") == "/boom" && e.dig("exceptions", 0, "stack").last["in_app"]
    },
    "a failed Solid Queue job is captured once, with the request's user and trace" => lambda {
      matches = errors.select { |e| e.dig("exceptions", 0, "value") == "receipt failed for 13" }
      e = matches.first
      server = span { |s| s["kind"] == 2 && s["attributes"]["url.path"] == "/orders/13" }
      matches.size == 1 && e.dig("mechanism", "type") == "job" && e["user_id"] == "42" && e["device_id"] == "d-13" &&
        server && e["trace_id"] == server["traceId"]
    },
    "a failed Sidekiq job is captured with the request's user" => lambda {
      e = error("audit failed for 13")
      e && e.dig("mechanism", "type") == "job" && e["user_id"] == "42"
    },
    "a request log carries the user and the request's trace" => lambda {
      l = log("order 7 viewed")
      server = span { |s| s["name"] == "GET /orders/:id" && s["attributes"]["url.path"] == "/orders/7" }
      l && server && l["attributes"]["user.id"] == "42" && l["traceId"] == server["traceId"] && l["resource"]["service.name"] == "e2e_shop"
    },
    "a job log continues the request's trace" => lambda {
      server = span { |s| s["attributes"]["url.path"] == "/orders/7" }
      server && log("receipt for order 7")&.dig("traceId") == server["traceId"] && log("audited order 7")&.dig("traceId") == server["traceId"]
    },
    "spans: the request, its query, its outgoing call and both jobs" => lambda {
      server = span { |s| s["name"] == "GET /orders/:id" && s["attributes"]["http.response.status_code"] == "200" }
      t = server && server["traceId"]
      t && span { |s| s["traceId"] == t && s["attributes"]["db.system.name"] == "sqlite" && s["attributes"]["db.query.text"].include?("queue_name = ?") } &&
        span { |s| s["traceId"] == t && s["kind"] == 3 && s["attributes"]["url.full"].to_s.end_with?("/v1/health") } &&
        span { |s| s["traceId"] == t && s["kind"] == 5 && s["name"] == "ReceiptJob" && s["attributes"]["messaging.system"] == "active_job" } &&
        span { |s| s["traceId"] == t && s["kind"] == 5 && s["name"] == "AuditWorker" && s["attributes"]["messaging.system"] == "sidekiq" }
    },
    "the outgoing request carries traceparent and the device in baggage" => lambda {
      r = requests.find { |x| x["path"] == "/v1/health" && x["headers"]["baggage"].to_s.include?("tasalio.device_id=d-e2e") }
      r && r["headers"]["traceparent"].to_s.match?(/\A00-\h{32}-\h{16}-0[01]\z/)
    },
    "the Solid Queue recurring task sends heartbeats" => -> { heartbeat?("tok-rails") },
    "the sidekiq-cron job sends heartbeats" => -> { heartbeat?("tok-sidekiq") },
    "a 404 is not an error" => -> { errors.none? { |e| e.dig("exceptions", 0, "type").to_s.include?("RoutingError") } }
  },
  "sinatra" => {
    "an event carries the device and session from the cookies" => lambda {
      events.any? { |e| e["name"] == "greeted" && e["device_id"] == "d-sin" && e["session_id"] == "s-sin" && e.dig("payload", "name") == "ada" }
    },
    "an error Sinatra rendered as a 500 arrives" => lambda {
      e = error("sinatra boom")
      e && e.dig("mechanism", "type") == "framework" && e.dig("mechanism", "handled") == false && e.dig("context", "$route") == "/boom"
    },
    "the request span continues the incoming traceparent" => lambda {
      span { |s| s["name"] == "GET /hello/:name" && s["traceId"] == "4bf92f3577b34da6a3ce929d0e0e4736" && s["parentSpanId"] == "00f067aa0ba902b7" }
    },
    "a log shares the request's trace" => -> { log("hello ada")&.dig("traceId") == "4bf92f3577b34da6a3ce929d0e0e4736" },
    "Tasalio.monitor sends a heartbeat" => -> { heartbeat?("tok-sinatra") }
  }
}.freeze

app = ARGV.fetch(0)
checks = CHECKS.fetch(app).merge(COMMON)
deadline = Time.now + Integer(ENV.fetch("E2E_WAIT", "45"))
results = {}
loop do
  results = checks.transform_values do |check|
    check.call ? true : false
  rescue StandardError => e
    "#{e.class}: #{e.message}"
  end
  break if results.values.all?(true) || Time.now > deadline

  sleep 1
end
results.each { |name, ok| puts "#{ok == true ? "ok  " : "FAIL"} #{name}#{ok == true || ok == false ? "" : " (#{ok})"}" }
exit(results.values.all?(true) ? 0 : 1)
