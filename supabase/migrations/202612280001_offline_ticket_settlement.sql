-- NUGUNA offline ticket + usage-based settlement foundation
-- This migration is intentionally isolated from the existing localStorage demo.
-- Apply only to a Supabase project after reviewing the rollout checklist in docs.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.nuguna_stores (
  id uuid primary key default gen_random_uuid(),
  brand_id text not null,
  name text not null,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.nuguna_store_staff (
  store_id uuid not null references public.nuguna_stores(id),
  user_id uuid not null references auth.users(id),
  staff_role text not null check (staff_role in ('manager', 'operator')),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (store_id, user_id)
);

create table if not exists public.nuguna_tickets (
  id uuid primary key default gen_random_uuid(),
  order_id text not null,
  order_item_id text not null,
  brand_id text not null,
  store_id uuid not null references public.nuguna_stores(id),
  seller_id text,
  qr_token_hash text not null unique,
  status text not null default 'issued'
    check (status in ('issued', 'redeemed', 'refunded')),
  consumer_paid_amount bigint not null check (consumer_paid_amount >= 0),
  brand_settlement_amount bigint not null check (brand_settlement_amount >= 0),
  seller_commission_amount bigint not null default 0 check (seller_commission_amount >= 0),
  platform_fee_amount bigint not null check (platform_fee_amount >= 0),
  brand_fee_rate numeric(5,2) not null default 13.00
    check (brand_fee_rate >= 0 and brand_fee_rate <= 100),
  seller_commission_rate numeric(5,2) not null default 5.00
    check (seller_commission_rate >= 0 and seller_commission_rate <= 8),
  valid_until timestamptz,
  redeemed_at timestamptz,
  refunded_at timestamptz,
  created_at timestamptz not null default now(),
  unique (order_id, order_item_id),
  constraint nuguna_ticket_state_timestamps check (
    (status <> 'redeemed' or redeemed_at is not null)
    and (status <> 'refunded' or refunded_at is not null)
  )
);

create index if not exists nuguna_tickets_store_status_idx
  on public.nuguna_tickets (store_id, status, created_at desc);
create index if not exists nuguna_tickets_seller_idx
  on public.nuguna_tickets (seller_id, status, created_at desc);
create index if not exists nuguna_tickets_brand_idx
  on public.nuguna_tickets (brand_id, status, created_at desc);

create table if not exists public.nuguna_settlement_ledger (
  id uuid primary key default gen_random_uuid(),
  ticket_id uuid not null references public.nuguna_tickets(id),
  beneficiary_type text not null check (beneficiary_type in ('seller', 'brand')),
  beneficiary_id text not null,
  bucket text not null check (bucket in ('pending', 'available')),
  entry_type text not null check (entry_type in ('credit', 'release', 'refund', 'payout')),
  amount bigint not null check (amount <> 0),
  idempotency_key text not null unique,
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists nuguna_ledger_beneficiary_idx
  on public.nuguna_settlement_ledger (beneficiary_type, beneficiary_id, bucket, created_at desc);
create index if not exists nuguna_ledger_ticket_idx
  on public.nuguna_settlement_ledger (ticket_id, created_at);

-- Balances are derived from append-only ledger entries; no mutable balance column.
create or replace view public.nuguna_settlement_balances as
select
  beneficiary_type,
  beneficiary_id,
  bucket,
  sum(amount)::bigint as balance_amount
from public.nuguna_settlement_ledger
group by beneficiary_type, beneficiary_id, bucket;

-- Ledger history is append-only. Corrections must be compensating entries.
create or replace function public.nuguna_reject_ledger_mutation()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  raise exception 'NUGUNA settlement ledger is append-only';
end;
$$;

drop trigger if exists nuguna_ledger_immutable on public.nuguna_settlement_ledger;
create trigger nuguna_ledger_immutable
before update or delete on public.nuguna_settlement_ledger
for each row execute function public.nuguna_reject_ledger_mutation();

alter table public.nuguna_stores enable row level security;
alter table public.nuguna_store_staff enable row level security;
alter table public.nuguna_tickets enable row level security;
alter table public.nuguna_settlement_ledger enable row level security;

drop policy if exists nuguna_staff_read_own_membership on public.nuguna_store_staff;
create policy nuguna_staff_read_own_membership
on public.nuguna_store_staff
for select to authenticated
using (user_id = auth.uid() and active = true);

-- No direct client policies are created for tickets, stores, or ledger.
-- Access is mediated by the RPCs below and server-side service-role workflows.

-- Called only by a trusted server after the PG reports a successful payment.
-- Amounts and rate snapshots must be calculated server-side from the agreed contract.
create or replace function public.nuguna_register_paid_ticket(
  p_order_id text,
  p_order_item_id text,
  p_brand_id text,
  p_store_id uuid,
  p_seller_id text,
  p_qr_token text,
  p_consumer_paid_amount bigint,
  p_brand_settlement_amount bigint,
  p_seller_commission_amount bigint,
  p_platform_fee_amount bigint,
  p_brand_fee_rate numeric default 13.00,
  p_seller_commission_rate numeric default 5.00,
  p_valid_until timestamptz default null
)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_ticket_id uuid;
  v_hash text;
begin
  if auth.role() <> 'service_role' then
    raise exception 'service role required';
  end if;
  if coalesce(length(trim(p_qr_token)), 0) < 32 then
    raise exception 'QR token must contain at least 32 characters';
  end if;
  if p_order_id is null or p_order_item_id is null or p_brand_id is null then
    raise exception 'order, order item, and brand identifiers are required';
  end if;
  if p_consumer_paid_amount < 0 or p_brand_settlement_amount < 0
     or p_seller_commission_amount < 0 or p_platform_fee_amount < 0 then
    raise exception 'amounts must be non-negative';
  end if;
  if p_brand_fee_rate < 0 or p_brand_fee_rate > 100
     or p_seller_commission_rate < 0 or p_seller_commission_rate > 8 then
    raise exception 'commission rate is outside the supported policy range';
  end if;
  if not exists (
    select 1 from public.nuguna_stores
    where id = p_store_id and brand_id = p_brand_id and active = true
  ) then
    raise exception 'active store for this brand was not found';
  end if;

  v_hash := encode(extensions.digest(convert_to(p_qr_token, 'UTF8'), 'sha256'), 'hex');

  insert into public.nuguna_tickets (
    order_id, order_item_id, brand_id, store_id, seller_id, qr_token_hash,
    consumer_paid_amount, brand_settlement_amount, seller_commission_amount,
    platform_fee_amount, brand_fee_rate, seller_commission_rate, valid_until
  ) values (
    p_order_id, p_order_item_id, p_brand_id, p_store_id, nullif(p_seller_id, ''),
    v_hash, p_consumer_paid_amount, p_brand_settlement_amount,
    p_seller_commission_amount, p_platform_fee_amount,
    p_brand_fee_rate, p_seller_commission_rate, p_valid_until
  )
  returning id into v_ticket_id;

  if nullif(p_seller_id, '') is not null and p_seller_commission_amount > 0 then
    insert into public.nuguna_settlement_ledger (
      ticket_id, beneficiary_type, beneficiary_id, bucket, entry_type, amount, idempotency_key
    ) values (
      v_ticket_id, 'seller', p_seller_id, 'pending', 'credit',
      p_seller_commission_amount, v_ticket_id::text || ':seller:pending:credit'
    );
  end if;

  insert into public.nuguna_settlement_ledger (
    ticket_id, beneficiary_type, beneficiary_id, bucket, entry_type, amount, idempotency_key
  ) values (
    v_ticket_id, 'brand', p_brand_id, 'pending', 'credit',
    p_brand_settlement_amount, v_ticket_id::text || ':brand:pending:credit'
  );

  return v_ticket_id;
end;
$$;

-- Store staff can redeem only tickets assigned to their active store.
-- Row locking + a conditional state transition prevents simultaneous double redemption.
create or replace function public.nuguna_redeem_ticket(p_qr_token text)
returns table(ticket_id uuid, redeemed_at timestamptz, status text)
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_ticket public.nuguna_tickets%rowtype;
  v_hash text;
  v_now timestamptz := now();
begin
  if auth.uid() is null then
    raise exception 'authentication required';
  end if;
  if coalesce(length(trim(p_qr_token)), 0) < 32 then
    raise exception 'invalid QR token';
  end if;

  v_hash := encode(extensions.digest(convert_to(p_qr_token, 'UTF8'), 'sha256'), 'hex');

  select t.* into v_ticket
  from public.nuguna_tickets t
  join public.nuguna_store_staff s
    on s.store_id = t.store_id
   and s.user_id = auth.uid()
   and s.active = true
  where t.qr_token_hash = v_hash
  for update of t;

  if not found then
    raise exception 'ticket not found or staff is not assigned to this store';
  end if;
  if v_ticket.status <> 'issued' then
    raise exception 'ticket is not redeemable (current status: %)', v_ticket.status;
  end if;
  if v_ticket.valid_until is not null and v_ticket.valid_until <= v_now then
    raise exception 'ticket validity period has ended';
  end if;

  update public.nuguna_tickets
     set status = 'redeemed', redeemed_at = v_now
   where id = v_ticket.id and status = 'issued';

  if not found then
    raise exception 'ticket was already processed';
  end if;

  -- Move pending amounts to available amounts in the same transaction.
  if v_ticket.seller_id is not null and v_ticket.seller_commission_amount > 0 then
    insert into public.nuguna_settlement_ledger
      (ticket_id, beneficiary_type, beneficiary_id, bucket, entry_type, amount, idempotency_key)
    values
      (v_ticket.id, 'seller', v_ticket.seller_id, 'pending', 'release',
       -v_ticket.seller_commission_amount, v_ticket.id::text || ':seller:pending:release'),
      (v_ticket.id, 'seller', v_ticket.seller_id, 'available', 'credit',
       v_ticket.seller_commission_amount, v_ticket.id::text || ':seller:available:credit');
  end if;

  insert into public.nuguna_settlement_ledger
    (ticket_id, beneficiary_type, beneficiary_id, bucket, entry_type, amount, idempotency_key)
  values
    (v_ticket.id, 'brand', v_ticket.brand_id, 'pending', 'release',
     -v_ticket.brand_settlement_amount, v_ticket.id::text || ':brand:pending:release'),
    (v_ticket.id, 'brand', v_ticket.brand_id, 'available', 'credit',
     v_ticket.brand_settlement_amount, v_ticket.id::text || ':brand:available:credit');

  return query select v_ticket.id, v_now, 'redeemed'::text;
end;
$$;

-- Before redemption, a refund cancels the pending credits.
-- Redeemed-ticket refunds are intentionally not automated: they need a reviewed
-- compensating-entry workflow once contractual refund responsibility is finalized.
create or replace function public.nuguna_refund_unredeemed_ticket(
  p_ticket_id uuid,
  p_reason text
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ticket public.nuguna_tickets%rowtype;
begin
  if auth.role() <> 'service_role' then
    raise exception 'service role required';
  end if;
  if coalesce(length(trim(p_reason)), 0) = 0 then
    raise exception 'refund reason is required';
  end if;

  select * into v_ticket
  from public.nuguna_tickets
  where id = p_ticket_id
  for update;

  if not found then
    raise exception 'ticket not found';
  end if;
  if v_ticket.status <> 'issued' then
    raise exception 'only an unused issued ticket can be refunded automatically';
  end if;

  update public.nuguna_tickets
     set status = 'refunded', refunded_at = now()
   where id = p_ticket_id and status = 'issued';

  if v_ticket.seller_id is not null and v_ticket.seller_commission_amount > 0 then
    insert into public.nuguna_settlement_ledger
      (ticket_id, beneficiary_type, beneficiary_id, bucket, entry_type, amount, idempotency_key, metadata)
    values
      (p_ticket_id, 'seller', v_ticket.seller_id, 'pending', 'refund',
       -v_ticket.seller_commission_amount, p_ticket_id::text || ':seller:pending:refund',
       jsonb_build_object('reason', p_reason));
  end if;

  insert into public.nuguna_settlement_ledger
    (ticket_id, beneficiary_type, beneficiary_id, bucket, entry_type, amount, idempotency_key, metadata)
  values
    (p_ticket_id, 'brand', v_ticket.brand_id, 'pending', 'refund',
     -v_ticket.brand_settlement_amount, p_ticket_id::text || ':brand:pending:refund',
     jsonb_build_object('reason', p_reason));

  return true;
end;
$$;

revoke all on function public.nuguna_register_paid_ticket(text,text,text,uuid,text,text,bigint,bigint,bigint,bigint,numeric,numeric,timestamptz) from public, anon, authenticated;
revoke all on function public.nuguna_redeem_ticket(text) from public, anon;
revoke all on function public.nuguna_refund_unredeemed_ticket(uuid,text) from public, anon, authenticated;
grant execute on function public.nuguna_register_paid_ticket(text,text,text,uuid,text,text,bigint,bigint,bigint,bigint,numeric,numeric,timestamptz) to service_role;
grant execute on function public.nuguna_redeem_ticket(text) to authenticated;
grant execute on function public.nuguna_refund_unredeemed_ticket(uuid,text) to service_role;

comment on table public.nuguna_tickets is
  'Offline tickets. QR tokens are stored only as SHA-256 hashes; raw tokens are returned only to the trusted issuer.';
comment on table public.nuguna_settlement_ledger is
  'Append-only settlement events. Pending credits are released to available only after successful in-store redemption.';
comment on column public.nuguna_tickets.brand_settlement_amount is
  'Server-calculated amount snapshot; formula remains subject to final PG and brand contract terms.';
comment on column public.nuguna_tickets.platform_fee_amount is
  'Server-calculated amount snapshot; no fee allocation formula is inferred by this migration.';
