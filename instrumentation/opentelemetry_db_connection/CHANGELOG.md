# Changelog

## Unreleased

* `db.client.connection.wait_time` and `db.client.connection.use_time` for every DBConnection
  pool, from its `[:db_connection, :checkout | :checkin]` telemetry events.
* `db.client.connection.count`, `db.client.connection.max` and
  `db.client.connection.pending_requests` for every pool that starts after `setup/0`, found by
  its `[:db_connection, :pool, :init]` telemetry event.
* `db.client.connection.count` with `state: used` counts the connections checked out, so a
  connection that is not connected is neither idle nor used.
* Each pool is read with `DBConnection.get_connection_metrics(pool, pool: pool_module)`, both
  taken from its `[:db_connection, :pool, :init]` event. Under `pool: DBConnection.Ownership`
  the ownership manager emits that event, so the pool gauges are read through the manager: a
  connection an ownership proxy holds counts once, as idle until a caller uses it, and callers
  queued on a proxy count as pending.
* A pool whose DBConnection's `[:db_connection, :pool, :init]` event has no `:pool_module` (so
  its `get_connection_metrics` has no `checked_out_conn_count` either) logs one warning when it
  starts and reports no pool gauges.
