-- Boonyang: only the stock sync may write botdata / inventdata.
--
-- The old Apps Script "Import" menu still deletes and re-inserts the whole table on every
-- click (~2.9 full rewrites/day, ~13,800 row writes/day), which keeps exhausting the
-- project's disk IO budget. The diff-based sync (edge function boonyang-stock-sync →
-- sync_stock_apply) is the only intended writer, so every other write is now rejected.
--
-- Effect on the old menu: its DELETE and INSERT both fail, so a click changes nothing
-- (Apps Script swallows the errors). Stock still refreshes from the hourly cron sync.
-- Once the new menu.js is pasted into Apps Script, the button goes through the sync again.
--
-- Manual fix-ups (SQL editor):  begin; set local app.stock_sync = 'on'; ...; commit;
-- Remove the guard:             drop trigger stock_write_guard on public.botdata;
--                               drop trigger stock_write_guard on public.inventdata;

create or replace function public.stock_write_guard()
returns trigger
language plpgsql
as $$
begin
  if coalesce(current_setting('app.stock_sync', true), '') <> 'on' then
    raise exception 'writes to % are only allowed through boonyang-stock-sync (diff sync). '
      'Old Apps Script import is disabled to protect disk IO; stock refreshes hourly.', tg_table_name
      using errcode = 'insufficient_privilege';
  end if;
  return null;
end;
$$;

drop trigger if exists stock_write_guard on public.botdata;
create trigger stock_write_guard
  before insert or update or delete or truncate on public.botdata
  for each statement execute function public.stock_write_guard();

drop trigger if exists stock_write_guard on public.inventdata;
create trigger stock_write_guard
  before insert or update or delete or truncate on public.inventdata
  for each statement execute function public.stock_write_guard();

-- The sync opens the gate for its own transaction only (is_local = true).
create or replace function public.sync_stock_apply(
  p_table          text,
  p_delete_ids     bigint[],
  p_insert         jsonb,
  p_expected_count int
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_ids      bigint[] := coalesce(p_delete_ids, '{}');
  v_current  int;
  v_deleted  int := 0;
  v_inserted int := 0;
begin
  if p_table not in ('botdata', 'inventdata') then
    raise exception 'sync_stock_apply: unknown table %', p_table;
  end if;

  perform pg_advisory_xact_lock(hashtext('boonyang_stock_sync:' || p_table));
  perform set_config('app.stock_sync', 'on', true);

  execute format('select count(*) from public.%I', p_table) into v_current;
  if v_current <> p_expected_count then
    raise exception 'sync_stock_apply: stale diff for % (expected % rows, found %) — another sync ran; retry',
      p_table, p_expected_count, v_current;
  end if;

  if p_table = 'botdata' then
    delete from public.botdata where id = any(v_ids);
    get diagnostics v_deleted = row_count;
    if v_deleted <> cardinality(v_ids) then
      raise exception 'sync_stock_apply: stale diff for botdata (% of % rows to delete were already gone) — retry',
        cardinality(v_ids) - v_deleted, cardinality(v_ids);
    end if;

    insert into public.botdata
      (item_code, field_unknown, item_name, lot_number, on_hand_quantity, alternative_key_1, alternative_key_2)
    select item_code, field_unknown, item_name, lot_number, coalesce(on_hand_quantity, 0),
           alternative_key_1, alternative_key_2
    from jsonb_populate_recordset(null::public.botdata, coalesce(p_insert, '[]'::jsonb));
    get diagnostics v_inserted = row_count;

  else
    delete from public.inventdata where id = any(v_ids);
    get diagnostics v_deleted = row_count;
    if v_deleted <> cardinality(v_ids) then
      raise exception 'sync_stock_apply: stale diff for inventdata (% of % rows to delete were already gone) — retry',
        cardinality(v_ids) - v_deleted, cardinality(v_ids);
    end if;

    insert into public.inventdata
      ("ItemName", "Standard", "ItemName2", "ItemName3", "OnhandQtyByTotalPiece")
    select "ItemName", "Standard", "ItemName2", "ItemName3", coalesce("OnhandQtyByTotalPiece", 0)
    from jsonb_populate_recordset(null::public.inventdata, coalesce(p_insert, '[]'::jsonb));
    get diagnostics v_inserted = row_count;
  end if;

  return jsonb_build_object('table', p_table, 'deleted', v_deleted, 'inserted', v_inserted);
end;
$$;

revoke all on function public.sync_stock_apply(text, bigint[], jsonb, int) from public, anon, authenticated;
grant execute on function public.sync_stock_apply(text, bigint[], jsonb, int) to service_role;
