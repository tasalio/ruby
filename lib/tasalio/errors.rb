# frozen_string_literal: true

module Tasalio
  # Ruby exceptions to the /v1/errors shape: the cause chain thrown first, each stack crash last.
  module Errors
    MAX_EXCEPTIONS = 5
    MAX_FRAMES = 50
    SDK_DIR = File.expand_path("..", __dir__)
    LINE = /\A(.+?):(\d+)(?::in [`'](.*)')?\z/

    module_function

    def chain(exception, root, lines)
      files = {}
      out = []
      seen = {}
      e = exception
      while e && out.size < MAX_EXCEPTIONS && !seen[e.object_id]
        seen[e.object_id] = true
        out << { "type" => Normalize.text(Normalize.type_name(e), 256), "value" => message(e, 8192 + Redact::SLACK),
                 "stack" => frames(e.backtrace_locations || e.backtrace, root, files, lines) }
        e = e.cause
      end
      out
    end

    def causes(exception)
      out = []
      e = exception
      while e && out.size < MAX_EXCEPTIONS && out.none? { |x| x.equal?(e) }
        out << e
        e = e.cause
      end
      out
    end

    def message(exception, bytes = 8192)
      Normalize.text(exception.message, bytes)
    rescue StandardError
      ""
    end

    # The caller's own stack, for a captured message.
    def here(root, lines)
      frames(caller_locations.reject { |l| l.path.to_s.start_with?(SDK_DIR) }, root, {}, lines)
    end

    def frames(trace, root, files, lines)
      Array(trace).first(MAX_FRAMES).filter_map { |l| frame(l, root, files, lines) }.reverse
    end

    # A backtrace line is cut before it is parsed: one of 10 MB costs what one of 2 KiB does.
    def frame(location, root, files, lines)
      if String === location
        m = LINE.match(Normalize.text(location, 2048)) or return nil
        path, line, label = m[1], m[2].to_i, m[3]
      else
        path, line, label = (location.absolute_path || location.path).to_s, location.lineno, location.label
      end
      local = path.start_with?(root) || !(File.absolute_path?(path) || path.start_with?("<", "(")) # config.ru, app.rb
      in_app = local && !path.match?(%r{(\A|/)(gems|vendor/bundle)/}) && !path.start_with?(SDK_DIR)
      frame = { "file" => Normalize.text(in_app ? path.delete_prefix(root).delete_prefix("/") : path, 512),
                "line" => line, "function" => Normalize.text(label, 512), "in_app" => in_app }
      add_context(frame, path, line, files, lines) if in_app && lines.positive?
      frame.compact
    end

    # Regular files of at most 2 MB (a FIFO would block). Client#plain filters each line and cuts it to 256 bytes.
    def add_context(frame, path, line, files, around)
      lines = files[path] ||= (File.file?(path) && File.size(path) <= 2_000_000 ? File.readlines(path, chomp: true) : [])
      return if line < 1 || line > lines.size

      clip = ->(ls) { ls.map { |s| Normalize.text(s, 256 + Redact::SLACK) } }
      frame["pre_context"] = clip.call(lines[[line - 1 - around, 0].max...(line - 1)])
      frame["context_line"] = Normalize.text(lines[line - 1], 256 + Redact::SLACK)
      frame["post_context"] = clip.call(lines[line, around] || [])
    rescue SystemCallError, IOError
      files[path] = []
    end
  end
end
