# frozen_string_literal: true

Sidekiq.configure_server do |config|
  config.on(:startup) do
    Sidekiq::Cron.configure { |c| c.cron_poll_interval = 1 }
    Sidekiq::Cron::Job.load_from_hash!("e2e_cron" => { "class" => "CronWorker", "cron" => "*/2 * * * * *" })
  end
end
