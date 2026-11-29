
begin;

create unique index if not exists stakes_internal_investment_payment_unique
  on public.stakes(internal_investment_payment_id)
  where internal_investment_payment_id is not null;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname='stakes_payment_provenance_ck'
  ) then
    alter table public.stakes
      add constraint stakes_payment_provenance_ck
      check (
        payment_record_id is not null
        or internal_investment_payment_id is not null
      );
  end if;
end $$;

commit;
