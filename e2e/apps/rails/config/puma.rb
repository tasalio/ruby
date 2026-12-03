# frozen_string_literal: true

workers 2
threads 2, 2
preload_app!
port ENV.fetch("PORT", 3000)
