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

module Billing
  class BaseJob
    include Sidekiq::Job
    sidekiq_options queue: :billing
  end

  class InvoiceJob < BaseJob
    def perform(invoice_id)
    end
  end
end

module Marketing
  class BaseJob
  end

  class CampaignJob < BaseJob
    def perform(campaign_id)
    end
  end
end

Sidekiq::Cron::Job.create(name: 'scheduled', cron: '0 * * * *', class: 'CleanupWorker')
