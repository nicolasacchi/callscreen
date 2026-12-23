# The stuck-call sweep, the screening reconcile and the health watchdog filter
# calls by flow_state or status every five minutes; with no index led by
# either, each run read the whole table. Three indexes matched no query at all.
class IndexCallsForWatchdogs < ActiveRecord::Migration[8.1]
  def change
    add_index :calls, :flow_state, if_not_exists: true
    add_index :calls, :status, if_not_exists: true

    remove_index :calls, column: %i[tenant_id flow_state], name: "index_calls_on_tenant_id_and_flow_state", if_exists: true
    remove_index :calls, column: %i[tenant_id unattributed], name: "index_calls_on_tenant_id_and_unattributed", if_exists: true
    # A prefix of every (tenant_id, …) composite index.
    remove_index :calls, column: :tenant_id, name: "index_calls_on_tenant_id", if_exists: true
  end
end
