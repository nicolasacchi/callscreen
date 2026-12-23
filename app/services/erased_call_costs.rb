# What deleted calls had cost. The money is spent all the same, so the cost page
# goes on counting it; CallEraser leaves the amounts in the audit trail.
class ErasedCallCosts
  Entry = Struct.new(:tenant_id, :at, :telnyx, :moonshot, keyword_init: true) do
    def total = telnyx + moonshot
  end

  # Calls made since `time`, of one tenant or of all.
  def self.since(time, tenant: nil)
    # A call is deleted after it was made, so the index on created_at narrows this.
    logs = AuditLog.where(action: CallEraser::AUDIT_ACTION, created_at: time..)
    logs = logs.where(tenant_id: tenant.id) if tenant
    logs.map { |log| entry(log) }.select { |entry| entry.at >= time }
  end

  def self.entry(log)
    Entry.new(tenant_id: log.tenant_id, at: Time.zone.iso8601(log.metadata["called_at"]),
              telnyx: log.metadata["telnyx_cost_usd"].to_f, moonshot: log.metadata["moonshot_cost_usd"].to_f)
  end
  private_class_method :entry
end
