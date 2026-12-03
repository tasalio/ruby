# frozen_string_literal: true

module Tasalio
  # Ruby exceptions to the /v1/errors shape: the cause chain thrown first, each stack crash last.
  module Errors
    MAX_EXCEPTIONS = 5
    MAX_FRAMES = 50
    CONTEXT_LINES = 5
    SDK_DIR = File.expand_path("..", __dir__)
    LINE = /\A(.+?):(\d+)(?::in [`'](.*)')?\z/

    module_function

    def chain(exception, root)
      files = {}
      out = []
      seen = {}
      e = exception
      while e && out.size < MAX_EXCEPTIONS && !seen[e.object_id]
        seen[e.object_id] = true
        out << { "type" => Normalize.text(e.class.name || "Exception", 256), "value" => message(e),
                 "stack" => frames(e.backtrace_locations || e.backtrace, root, files) }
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

    def message(exception)
      Normalize.text(exception.message, 8192)
    rescue StandardError
      ""
    end

    # The caller's own stack, for a captured message.
    def here(root)
      frames(caller_locations.reject { |l| l.path.to_s.start_with?(SDK_DIR) }, root, {})
    end

    def frames(trace, root, files)
      Array(trace).first(MAX_FRAMES).filter_map { |l| frame(l, root, files) }.reverse
    end

    def frame(location, root, files)
      if String === location
        m = LINE.match(location) or return nil
        path, line, label = m[1], m[2].to_i, m[3]
      else
        path, line, label = (location.absolute_path || location.path).to_s, location.lineno, location.label
      end
      local = path.start_with?(root) || !(File.absolute_path?(path) || path.start_with?("<", "(")) # config.ru, app.rb
      in_app = local && !path.match?(%r{(\A|/)(gems|vendor/bundle)/}) && !path.start_with?(SDK_DIR)
      frame = { "file" => Normalize.text(in_app ? path.delete_prefix(root).delete_prefix("/") : path, 512),
                "line" => line, "function" => Normalize.text(label, 512), "in_app" => in_app }
      add_context(frame, path, line, files) if in_app
      frame.compact
    end

    def add_context(frame, path, line, files)
      lines = files[path] ||= (File.size(path) < 1_000_000 ? File.readlines(path, chomp: true) : [])
      return if line < 1 || line > lines.size

      clip = ->(ls) { ls.map { |s| Normalize.text(s, 512) } }
      frame["pre_context"] = clip.call(lines[[line - 1 - CONTEXT_LINES, 0].max...(line - 1)])
      frame["context_line"] = Normalize.text(lines[line - 1], 512)
      frame["post_context"] = clip.call(lines[line, CONTEXT_LINES] || [])
    rescue SystemCallError, IOError
      files[path] = []
    end
  end
end
