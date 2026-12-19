class InventoryWorker
  include Sidekiq::Job
  sidekiq_options queue: :inventory, retry: false

  def perform(item_id, force = false)
  end
end

class CleanupWorker
  include Sidekiq::Worker

  def perform(older_than)
  end
end

class UnrelatedWorker
  def perform(unrelated)
  end
end

class ReportJobBase
  include Sidekiq::Job
  sidekiq_options queue: :reports
end

class ReportJob < ReportJobBase
  def perform(report_id)
  end
end

Sidekiq::Cron::Job.create(name: 'scheduled', cron: '0 * * * *', class: 'CleanupWorker')
