require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "socket"
require "yaml"
require "sidekiq"
require "sidekiq-cron"
require "sidekiq/api"
require "sidekiq/cron/job"
require "sidekiq/cron/poller"
require_relative "../../lib/cron_schedule_recovery"

class RecoveryTestJob
  include Sidekiq::Job
end

# Uses a disposable Redis process, never the application's configured Redis.
class CronScheduleRecoveryTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir("cron-recovery")
    socket = TCPServer.new("127.0.0.1", 0)
    port = socket.addr[1]
    socket.close
    @redis_pid = Process.spawn("redis-server", "--port", port.to_s, "--bind", "127.0.0.1", "--save", "", "--appendonly", "no", out: File::NULL, err: File::NULL)
    config = Sidekiq::Config.new
    @config = config
    config.redis = { url: "redis://127.0.0.1:#{port}/0" }
    @pool = config.redis_pool
    100.times do
      break if @pool.with { |redis| redis.ping } == "PONG"
    rescue RedisClient::CannotConnectError
      sleep 0.02
    end
    schedule_file = File.join(@directory, "schedule.yml")
    File.write(schedule_file, { "weekly" => { "class" => "RecoveryTestJob", "cron" => "* * * * *" }, "other" => { "class" => "RecoveryTestJob", "cron" => "* * * * *" } }.to_yaml)
    @previous_schedule_file = Sidekiq::Cron.configuration.cron_schedule_file
    Sidekiq::Cron.configure { |cron| cron.cron_schedule_file = schedule_file }
    @poller = Class.new(Sidekiq::Cron::Poller) { prepend CronScheduleRecovery }.new(config)
  end

  def teardown
    Sidekiq::Cron.configure { |cron| cron.cron_schedule_file = @previous_schedule_file }
    @pool&.shutdown { |connection| connection.close }
    Process.kill("TERM", @redis_pid) if @redis_pid
    Process.wait(@redis_pid) if @redis_pid
    FileUtils.remove_entry(@directory) if @directory
  end

  def with_redis(&block)
    Sidekiq.stub(:default_configuration, @config, &block)
  end

  def test_recovers_after_redis_loss_without_restarting_poller_and_enqueues_once
    with_redis do
      @poller.enqueue
      assert_equal %w[other weekly], Sidekiq::Cron::Job.all.map(&:name).sort
      Sidekiq.redis(&:flushdb)
      assert_empty Sidekiq::Cron::Job.all
      @poller.enqueue
      assert_equal %w[other weekly], Sidekiq::Cron::Job.all.map(&:name).sort
      assert Sidekiq::Cron::Job.all.all? { |job| job.source == "schedule" }
      future = Time.now + 65
      Time.stub(:now, future) do
        @poller.enqueue
        assert_equal 2, Sidekiq::Queue.new.size
        @poller.enqueue
        assert_equal 2, Sidekiq::Queue.new.size
      end
    end
  end

  def test_preserves_disabled_jobs_and_enqueue_history_when_repairing_partial_loss
    with_redis do
      @poller.enqueue
      job = Sidekiq::Cron::Job.find("weekly")
      job.disable!
      before = job.to_hash
      Sidekiq::Cron::Job.destroy("other")
      @poller.enqueue
      assert_equal before, Sidekiq::Cron::Job.find("weekly").to_hash
      assert Sidekiq::Cron::Job.find("other")
    end
  end
end
