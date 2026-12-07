# Cron definitions live in Redis. Restore missing definitions on every poll,
# rather than only at boot, so an empty Redis cannot silently disable scheduling.
module CronScheduleRecovery
  def enqueue
    restore_missing_schedules
    super
  end

  private

  def restore_missing_schedules
    @application_schedule ||= YAML.load_file(Sidekiq::Cron.configuration.cron_schedule_file)
    existing_names = Sidekiq::Cron::Job.all.map(&:name)
    missing = @application_schedule.reject { |name, _| existing_names.include?(name) }
    return if missing.empty?

    errors = Sidekiq::Cron::Job.load_from_hash(missing, source: "schedule")
    raise "Could not restore cron schedules: #{errors.inspect}" if errors.any?

    Sidekiq.logger.warn "Restored missing cron schedules: #{missing.keys.join(', ')}"
  rescue => error
    # Let the normal poller keep running even if recovery fails temporarily.
    Sidekiq.logger.error "Cron schedule recovery failed: #{error.class}: #{error.message}"
    Sidekiq.handle_exception(error)
  end
end
