# frozen_string_literal: true

module Tasalio
  # What start_heartbeat returns: a worker's sign of life, pinged by the client's background sender.
  class Heartbeat
    attr_reader :next_at

    def initialize(client, handle, interval, now)
      @client = client
      @handle = handle
      @interval = interval
      @next_at = now + interval
    end

    def tick(*)
      @ticked = @ticks = true
      nil
    end

    def stop(*)
      @client&.stop_heartbeat(@handle)
      nil
    end

    # Under the sender's lock: true when its time has come, which also sets the next.
    def due?(now)
      return false if @next_at > now

      @next_at = now + @interval
      true
    end

    # Once tick has been used, a ping goes only when there was a tick since the last: a stuck loop goes silent.
    def ping
      return if @ticks && !@ticked

      @ticked = false
      @client.check_in(@handle, :ok)
    end
  end
end
