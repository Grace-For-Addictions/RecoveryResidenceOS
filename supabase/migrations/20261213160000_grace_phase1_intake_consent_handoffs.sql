-- ============================================================================
-- GRACE PHASE 1 — INTAKE CONSENT GATE · EXTERNAL REFERRAL DISCLOSURES ·
-- WARM HANDOFFS & CRISIS ESCALATION · IDEMPOTENT WRITES
--
-- Adapted from the recoverycommunity.app Phase 1 handoff spec onto the
-- existing architecture. Additive only. Deliberately does NOT create the
-- spec's parallel objects:
--   * no gfa_justice.sober_living_applications  -> extends gfa_residence.applications
--   * no gfa_core.participants                  -> gfa_ui.participant_profiles stays the identity spine
--   * no gfa_reporting.audit_log                -> gfa_residence.residence_audit_log
--                                                  (append-only; no direct insert policy)
--   * no boolean-only external-sharing consent  -> residents disclose only under an executed
--                                                  releases_of_information record (has_executed_roi)
-- RLS vocabulary reused: is_admin(), gfa_residence.operates_residence(),
-- gfa_ui.my_participant_id().
--
-- Open items are recorded in decision_register (GH-P1-D01..D05) and are never
-- filled with invented values.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Consent gate on applications
--    Nothing from an application (including substance use, MOUD, medical or
--    safety answers) is stored unless the person explicitly gives general
--    intake consent. External-referral consent is a separate, optional choice.
-- ---------------------------------------------------------------------------
alter table gfa_residence.applications
  add column if not exists consent_general_intake    boolean not null default false,
  add column if not exists consent_external_referral boolean not null default false,
  add column if not exists consent_text_version      text,
  add column if not exists consent_recorded_at       timestamptz,
  add column if not exists idempotency_key           text,
  add column if not exists submission_channel        text not null default 'web_form',
  add column if not exists entered_by                uuid,
  add column if not exists entry_mode                text not null default 'self';

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'applications_submission_channel_chk') then
    alter table gfa_residence.applications add constraint applications_submission_channel_chk
      check (submission_channel in ('web_form','phone_voice','staff_assisted','kiosk'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'applications_entry_mode_chk') then
    alter table gfa_residence.applications add constraint applications_entry_mode_chk
      check (entry_mode in ('self','assisted'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'applications_idempotency_key_len_chk') then
    alter table gfa_residence.applications add constraint applications_idempotency_key_len_chk
      check (idempotency_key is null or char_length(idempotency_key) between 8 and 128);
  end if;
end $$;

-- a retried or double-clicked submission can never create a second row
create unique index if not exists applications_idempotency_key_uq
  on gfa_residence.applications (idempotency_key) where idempotency_key is not null;

create or replace function gfa_residence.application_consent_gate()
returns trigger
language plpgsql
set search_path = gfa_residence, public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    if not coalesce(new.consent_general_intake, false) then
      raise exception 'CONSENT_REQUIRED: general intake consent is required before an application can be stored'
        using errcode = 'check_violation';
    end if;
    if new.consent_text_version is null or btrim(new.consent_text_version) = '' then
      raise exception 'CONSENT_REQUIRED: consent_text_version must identify the consent wording shown'
        using errcode = 'check_violation';
    end if;
    -- server-controlled provenance; never trusted from the client
    new.consent_recorded_at := now();
    new.entered_by := auth.uid();
    if auth.uid() is null then
      new.entry_mode := 'self';
    end if;
  elsif new.consent_general_intake is distinct from old.consent_general_intake
     or new.consent_external_referral is distinct from old.consent_external_referral then
    if new.consent_text_version is null or btrim(new.consent_text_version) = '' then
      raise exception 'CONSENT_REQUIRED: consent changes must record consent_text_version'
        using errcode = 'check_violation';
    end if;
    new.consent_recorded_at := now();
  end if;
  return new;
end; $$;

drop trigger if exists trg_application_consent_gate on gfa_residence.applications;
create trigger trg_application_consent_gate
  before insert or update on gfa_residence.applications
  for each row execute function gfa_residence.application_consent_gate();

-- Audit: consent facts only. No names, contact details, or recovery answers.
create or replace function gfa_residence.application_audit()
returns trigger
language plpgsql security definer
set search_path = gfa_residence, public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    insert into gfa_residence.residence_audit_log
      (event_type, residence_id, subject_table, subject_id, detail)
    values ('application_submitted', new.residence_id, 'applications', new.id,
            jsonb_build_object('consent_general_intake', new.consent_general_intake,
                               'consent_external_referral', new.consent_external_referral,
                               'consent_text_version', new.consent_text_version,
                               'submission_channel', new.submission_channel,
                               'entry_mode', new.entry_mode));
  elsif new.consent_general_intake is distinct from old.consent_general_intake
     or new.consent_external_referral is distinct from old.consent_external_referral then
    insert into gfa_residence.residence_audit_log
      (event_type, residence_id, subject_table, subject_id, detail)
    values ('application_consent_changed', new.residence_id, 'applications', new.id,
            jsonb_build_object('consent_general_intake', new.consent_general_intake,
                               'consent_external_referral', new.consent_external_referral,
                               'consent_text_version', new.consent_text_version));
  end if;
  return new;
end; $$;

drop trigger if exists trg_application_audit on gfa_residence.applications;
create trigger trg_application_audit
  after insert or update on gfa_residence.applications
  for each row execute function gfa_residence.application_audit();

-- Public submission now also requires consent at the policy layer
-- (enforced twice: policy + trigger).
drop policy if exists app_public_insert on gfa_residence.applications;
create policy app_public_insert on gfa_residence.applications for insert
  to anon, authenticated
  with check (status = 'submitted' and consent_general_intake = true and certified);

-- ---------------------------------------------------------------------------
-- 2. External referral disclosures (42 CFR Part 2 § 2.32 notice required)
--    Every outbound share of a person's information with an outside partner is
--    a row here. Residents: only under an executed, unexpired, unrevoked ROI
--    covering 'external_referral' for that recipient. Applicants (no
--    participant profile yet): only with the application's external-referral
--    consent AND a recorded confirmation of this specific recipient — see
--    GH-P1-D05 for the pending legal review of that path.
-- ---------------------------------------------------------------------------
create table if not exists gfa_residence.external_referral_disclosures (
  id                     uuid primary key default gen_random_uuid(),
  idempotency_key        text not null unique check (char_length(idempotency_key) between 8 and 128),
  residence_id           uuid not null references gfa_residence.residences(id),
  resident_id            uuid references gfa_ui.participant_profiles(id),
  application_id         uuid references gfa_residence.applications(id),
  recipient_name         text not null,
  recipient_agency       text,
  purpose                text not null,
  categories             jsonb not null default '[]'::jsonb
                         check (jsonb_typeof(categories) = 'array' and jsonb_array_length(categories) > 0),
  consent_basis          text not null check (consent_basis in ('executed_roi','application_consent')),
  roi_id                 uuid references gfa_residence.releases_of_information(id),
  applicant_confirmed_recipient_at timestamptz,
  redisclosure_notice_document_code text not null,      -- gh_documents code of the § 2.32 notice (GH-P1-D01)
  redisclosure_notice_attached boolean not null check (redisclosure_notice_attached),
  disclosed_by           uuid,
  entry_mode             text not null default 'assisted' check (entry_mode in ('self','assisted')),
  created_at             timestamptz not null default now(),
  constraint erd_exactly_one_subject check (num_nonnulls(resident_id, application_id) = 1),
  constraint erd_basis_matches_subject check (
    (resident_id is not null and consent_basis = 'executed_roi' and roi_id is not null)
    or (application_id is not null and consent_basis = 'application_consent'
        and applicant_confirmed_recipient_at is not null)
  )
);

create index if not exists erd_resident_idx    on gfa_residence.external_referral_disclosures (resident_id, created_at desc);
create index if not exists erd_application_idx on gfa_residence.external_referral_disclosures (application_id, created_at desc);

create or replace function gfa_residence.external_referral_disclosure_gate()
returns trigger
language plpgsql security definer
set search_path = gfa_residence, public, pg_temp
as $$
declare
  v_app gfa_residence.applications%rowtype;
  v_roi gfa_residence.releases_of_information%rowtype;
  v_recipient_ok boolean;
begin
  if tg_op <> 'INSERT' then
    raise exception 'External referral disclosures are a permanent record; they are never edited or deleted';
  end if;

  new.disclosed_by := auth.uid();

  if new.resident_id is not null then
    select * into v_roi from gfa_residence.releases_of_information where id = new.roi_id;
    if not found or v_roi.resident_id <> new.resident_id then
      raise exception 'BLOCKED: roi_id does not belong to this resident';
    end if;
    -- null-safe recipient match: the ROI must name this recipient (by name or agency)
    v_recipient_ok := coalesce(v_roi.recipient_name = new.recipient_name, false)
                   or coalesce(v_roi.recipient_name = new.recipient_agency, false)
                   or coalesce(v_roi.recipient_agency = new.recipient_name, false)
                   or coalesce(v_roi.recipient_agency = new.recipient_agency, false);
    if v_roi.executed_at is null or v_roi.revoked_at is not null
       or (v_roi.expires_at is not null and v_roi.expires_at <= now())
       or not coalesce(v_roi.categories ? 'external_referral', false)
       or not v_recipient_ok then
      raise exception 'BLOCKED: no executed, unexpired, unrevoked ROI covering external_referral for this recipient';
    end if;
  else
    select * into v_app from gfa_residence.applications where id = new.application_id;
    if not found or v_app.residence_id <> new.residence_id then
      raise exception 'BLOCKED: application not found for this residence';
    end if;
    if not v_app.consent_general_intake or not v_app.consent_external_referral then
      raise exception 'BLOCKED: the applicant has not consented to external referral sharing';
    end if;
  end if;
  return new;
end; $$;

drop trigger if exists trg_erd_gate on gfa_residence.external_referral_disclosures;
create trigger trg_erd_gate
  before insert or update or delete on gfa_residence.external_referral_disclosures
  for each row execute function gfa_residence.external_referral_disclosure_gate();

create or replace function gfa_residence.external_referral_disclosure_audit()
returns trigger
language plpgsql security definer
set search_path = gfa_residence, public, pg_temp
as $$
begin
  insert into gfa_residence.residence_audit_log
    (event_type, resident_id, residence_id, subject_table, subject_id, detail)
  values ('external_referral_disclosed', new.resident_id, new.residence_id,
          'external_referral_disclosures', new.id,
          jsonb_build_object('recipient', new.recipient_name, 'categories', new.categories,
                             'consent_basis', new.consent_basis,
                             'notice_document_code', new.redisclosure_notice_document_code));
  return new;
end; $$;

drop trigger if exists trg_erd_audit on gfa_residence.external_referral_disclosures;
create trigger trg_erd_audit
  after insert on gfa_residence.external_referral_disclosures
  for each row execute function gfa_residence.external_referral_disclosure_audit();

alter table gfa_residence.external_referral_disclosures enable row level security;

drop policy if exists erd_operator on gfa_residence.external_referral_disclosures;
create policy erd_operator on gfa_residence.external_referral_disclosures for select
  using (gfa_residence.operates_residence(residence_id));
drop policy if exists erd_operator_insert on gfa_residence.external_referral_disclosures;
create policy erd_operator_insert on gfa_residence.external_referral_disclosures for insert
  with check (gfa_residence.operates_residence(residence_id));
drop policy if exists erd_admin on gfa_residence.external_referral_disclosures;
create policy erd_admin on gfa_residence.external_referral_disclosures for select using (is_admin());
drop policy if exists erd_admin_insert on gfa_residence.external_referral_disclosures;
create policy erd_admin_insert on gfa_residence.external_referral_disclosures for insert with check (is_admin());
-- a resident may always see who their information was shared with
drop policy if exists erd_self_read on gfa_residence.external_referral_disclosures;
create policy erd_self_read on gfa_residence.external_referral_disclosures for select
  using (resident_id is not null and resident_id = gfa_ui.my_participant_id());

-- ---------------------------------------------------------------------------
-- 3. Warm handoffs & crisis escalation (< 5 minute target)
--    A crisis row cannot exist unless the 988 resource was actually delivered
--    and the outbound message is referenced (set by the server after it
--    confirms delivery — never forced true). Summaries are stored only with
--    the person's consent, or under a 42 CFR § 2.51 medical emergency.
-- ---------------------------------------------------------------------------
create table if not exists gfa_residence.handoffs (
  id                        uuid primary key default gen_random_uuid(),
  idempotency_key           text not null unique check (char_length(idempotency_key) between 8 and 128),
  mode                      text not null check (mode in ('warm_handoff','crisis_protocol')),
  target_role               text not null
                            check (target_role in ('peer_navigator','housing_coordinator','house_manager',
                                                   'volunteer_lead','on_call_lead')),
  residence_id              uuid references gfa_residence.residences(id),
  participant_id            uuid references gfa_ui.participant_profiles(id),
  application_id            uuid references gfa_residence.applications(id),
  session_ref               text check (session_ref is null or char_length(session_ref) <= 128), -- opaque id, never message text
  channel                   text not null
                            check (channel in ('phone_voice','web_chat','kiosk','staff_assisted','sms')),
  crisis_tier               smallint not null default 1 check (crisis_tier between 1 and 5),
  resource_988_delivered_at timestamptz,
  resource_988_message_ref  text check (resource_988_message_ref is null or char_length(resource_988_message_ref) <= 256),
  human_available_at_dispatch boolean not null default false,
  consent_to_share_summary  boolean not null default false,
  part2_medical_emergency   boolean not null default false,  -- 42 CFR § 2.51
  approved_summary          text check (approved_summary is null or char_length(approved_summary) <= 1000),
  sla_target_seconds        integer not null default 300 check (sla_target_seconds between 30 and 3600),
  status                    text not null default 'queued'
                            check (status in ('queued','dispatched','dispatch_failed','acknowledged',
                                              'escalated_backup','resolved','cancelled')),
  dispatched_at             timestamptz,
  acknowledged_at           timestamptz,
  acknowledged_by           uuid,
  escalated_at              timestamptz,
  resolved_at               timestamptz,
  resolution_note           text check (resolution_note is null or char_length(resolution_note) <= 500),
  requested_by              uuid,
  entry_mode                text not null default 'system' check (entry_mode in ('self','assisted','system')),
  created_at                timestamptz not null default now(),
  updated_at                timestamptz not null default now(),
  constraint handoff_crisis_requires_988 check (
    mode <> 'crisis_protocol'
    or (resource_988_delivered_at is not null and resource_988_message_ref is not null
        and crisis_tier >= 3 and target_role = 'on_call_lead')),
  constraint handoff_warm_tier check (mode <> 'warm_handoff' or crisis_tier <= 2),
  constraint handoff_emergency_only_in_crisis check (not part2_medical_emergency or mode = 'crisis_protocol'),
  constraint handoff_summary_requires_basis check (
    approved_summary is null or consent_to_share_summary
    or (mode = 'crisis_protocol' and part2_medical_emergency))
);

create index if not exists handoffs_queue_idx       on gfa_residence.handoffs (status, mode, created_at);
create index if not exists handoffs_participant_idx on gfa_residence.handoffs (participant_id, created_at desc);
create index if not exists handoffs_residence_idx   on gfa_residence.handoffs (residence_id, created_at desc);

-- Lifecycle guard: what was requested is permanent; only the response moves.
create or replace function gfa_residence.handoff_guard()
returns trigger
language plpgsql
set search_path = gfa_residence, public, pg_temp
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'Handoff records are never deleted';
  end if;
  if tg_op = 'INSERT' then
    new.requested_by := auth.uid();
    new.status := 'queued';
    new.dispatched_at := null; new.acknowledged_at := null; new.acknowledged_by := null;
    new.escalated_at := null; new.resolved_at := null;
    return new;
  end if;

  if (new.idempotency_key, new.mode, new.target_role, new.residence_id, new.participant_id,
      new.application_id, new.session_ref, new.channel, new.crisis_tier,
      new.resource_988_delivered_at, new.resource_988_message_ref, new.human_available_at_dispatch,
      new.consent_to_share_summary, new.part2_medical_emergency, new.approved_summary,
      new.sla_target_seconds, new.requested_by, new.entry_mode, new.created_at)
     is distinct from
     (old.idempotency_key, old.mode, old.target_role, old.residence_id, old.participant_id,
      old.application_id, old.session_ref, old.channel, old.crisis_tier,
      old.resource_988_delivered_at, old.resource_988_message_ref, old.human_available_at_dispatch,
      old.consent_to_share_summary, old.part2_medical_emergency, old.approved_summary,
      old.sla_target_seconds, old.requested_by, old.entry_mode, old.created_at) then
    raise exception 'A handoff request is immutable; only its status and response fields may change';
  end if;

  if new.status is distinct from old.status then
    if not (
         (old.status = 'queued'           and new.status in ('dispatched','dispatch_failed','escalated_backup','acknowledged','cancelled'))
      or (old.status = 'dispatched'       and new.status in ('acknowledged','escalated_backup'))
      or (old.status = 'dispatch_failed'  and new.status in ('dispatched','escalated_backup'))
      or (old.status = 'escalated_backup' and new.status in ('acknowledged','dispatched'))
      or (old.status = 'acknowledged'     and new.status = 'resolved')
    ) then
      raise exception 'Invalid handoff status transition: % -> %', old.status, new.status;
    end if;
    if new.status = 'cancelled' and old.mode = 'crisis_protocol' then
      raise exception 'A crisis escalation cannot be cancelled; acknowledge and resolve it';
    end if;
    case new.status
      when 'dispatched'       then new.dispatched_at   := coalesce(new.dispatched_at, now());
      when 'acknowledged'     then new.acknowledged_at := now(); new.acknowledged_by := auth.uid();
      when 'escalated_backup' then new.escalated_at    := now();
      when 'resolved'         then new.resolved_at     := now();
      else null;
    end case;
  else
    -- timestamps only move with a status change
    new.dispatched_at := old.dispatched_at; new.acknowledged_at := old.acknowledged_at;
    new.acknowledged_by := old.acknowledged_by; new.escalated_at := old.escalated_at;
    new.resolved_at := old.resolved_at;
  end if;
  new.updated_at := now();
  return new;
end; $$;

drop trigger if exists trg_handoff_guard on gfa_residence.handoffs;
create trigger trg_handoff_guard
  before insert or update or delete on gfa_residence.handoffs
  for each row execute function gfa_residence.handoff_guard();

-- Outbox for alert delivery. The payload is structurally limited to routing
-- fields: no name, phone, summary, or recovery details can ever be placed in
-- an SMS/email/push message from this table.
create table if not exists gfa_residence.handoff_dispatches (
  id             uuid primary key default gen_random_uuid(),
  handoff_id     uuid not null references gfa_residence.handoffs(id),
  channel        text not null check (channel in ('staff_portal','sms','email','push')),
  recipient_role text not null,
  payload        jsonb not null,
  status         text not null default 'pending' check (status in ('pending','sent','failed')),
  attempts       integer not null default 0 check (attempts >= 0),
  last_error     text check (last_error is null or char_length(last_error) <= 500),
  created_at     timestamptz not null default now(),
  sent_at        timestamptz,
  constraint dispatch_payload_routing_only check (
    jsonb_typeof(payload) = 'object'
    and (payload - array['handoff_id','mode','target_role','crisis_tier','sla_target_seconds','portal_path']) = '{}'::jsonb)
);

create index if not exists handoff_dispatches_pending_idx
  on gfa_residence.handoff_dispatches (status, created_at) where status = 'pending';

create or replace function gfa_residence.handoff_routing_payload(h gfa_residence.handoffs)
returns jsonb language sql immutable as $$
  select jsonb_build_object(
    'handoff_id', h.id, 'mode', h.mode, 'target_role', h.target_role,
    'crisis_tier', h.crisis_tier, 'sla_target_seconds', h.sla_target_seconds,
    'portal_path', '/staff/handoffs/' || h.id::text)
$$;

create or replace function gfa_residence.handoff_after_write()
returns trigger
language plpgsql security definer
set search_path = gfa_residence, public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    -- every request is queued for delivery the moment it exists
    insert into gfa_residence.handoff_dispatches (handoff_id, channel, recipient_role, payload)
    values (new.id, 'staff_portal', new.target_role, gfa_residence.handoff_routing_payload(new));
    insert into gfa_residence.residence_audit_log
      (event_type, resident_id, residence_id, subject_table, subject_id, detail)
    values (case when new.mode = 'crisis_protocol' then 'crisis_escalation_created' else 'warm_handoff_created' end,
            new.participant_id, new.residence_id, 'handoffs', new.id,
            jsonb_build_object('mode', new.mode, 'target_role', new.target_role,
                               'crisis_tier', new.crisis_tier, 'channel', new.channel,
                               'resource_988_delivered', new.resource_988_delivered_at is not null,
                               'summary_shared', new.approved_summary is not null,
                               'part2_medical_emergency', new.part2_medical_emergency));
  elsif new.status is distinct from old.status then
    insert into gfa_residence.residence_audit_log
      (event_type, resident_id, residence_id, subject_table, subject_id, detail)
    values ('handoff_status_changed', new.participant_id, new.residence_id, 'handoffs', new.id,
            jsonb_build_object('from', old.status, 'to', new.status, 'mode', new.mode,
                               'seconds_since_request', extract(epoch from now() - new.created_at)::int));
  end if;
  return new;
end; $$;

drop trigger if exists trg_handoff_after_write on gfa_residence.handoffs;
create trigger trg_handoff_after_write
  after insert or update on gfa_residence.handoffs
  for each row execute function gfa_residence.handoff_after_write();

-- SLA watchdog: anything still waiting past its target is escalated to the
-- backup lead and re-queued for delivery. Run by the server (cron / Edge
-- Function) only.
create or replace function gfa_residence.escalate_overdue_handoffs()
returns setof uuid
language plpgsql security definer
set search_path = gfa_residence, public, pg_temp
as $$
declare r gfa_residence.handoffs%rowtype;
begin
  for r in
    select * from gfa_residence.handoffs
    where status in ('queued','dispatched','dispatch_failed')
      and created_at + make_interval(secs => sla_target_seconds) < now()
    for update skip locked
  loop
    update gfa_residence.handoffs set status = 'escalated_backup' where id = r.id;
    insert into gfa_residence.handoff_dispatches (handoff_id, channel, recipient_role, payload)
    values (r.id, 'staff_portal', 'backup_on_call_lead', gfa_residence.handoff_routing_payload(r));
    return next r.id;
  end loop;
end; $$;

revoke all on function gfa_residence.escalate_overdue_handoffs() from public, anon, authenticated;
grant execute on function gfa_residence.escalate_overdue_handoffs() to service_role;

create or replace view gfa_residence.handoff_sla_status
with (security_invoker = true) as
  select h.id, h.mode, h.target_role, h.residence_id, h.crisis_tier, h.status, h.created_at,
         h.acknowledged_at,
         extract(epoch from coalesce(h.acknowledged_at, now()) - h.created_at)::int as seconds_to_ack,
         (coalesce(h.acknowledged_at, now()) - h.created_at) > make_interval(secs => h.sla_target_seconds) as sla_breached
  from gfa_residence.handoffs h;

alter table gfa_residence.handoffs           enable row level security;
alter table gfa_residence.handoff_dispatches enable row level security;

-- People may ask for a person themselves; crisis rows come only from the
-- server (service_role) or residence staff, because the 988 delivery
-- evidence must be server-verified.
drop policy if exists ho_self_read on gfa_residence.handoffs;
create policy ho_self_read on gfa_residence.handoffs for select
  using (participant_id is not null and participant_id = gfa_ui.my_participant_id());
drop policy if exists ho_self_request on gfa_residence.handoffs;
create policy ho_self_request on gfa_residence.handoffs for insert
  with check (mode = 'warm_handoff' and entry_mode = 'self'
              and participant_id is not null and participant_id = gfa_ui.my_participant_id());
drop policy if exists ho_operator on gfa_residence.handoffs;
create policy ho_operator on gfa_residence.handoffs for all
  using (residence_id is not null and gfa_residence.operates_residence(residence_id))
  with check (residence_id is not null and gfa_residence.operates_residence(residence_id));
drop policy if exists ho_admin on gfa_residence.handoffs;
create policy ho_admin on gfa_residence.handoffs for all using (is_admin()) with check (is_admin());

-- Dispatch rows are written only by triggers / the server; staff may read.
drop policy if exists hd_operator_read on gfa_residence.handoff_dispatches;
create policy hd_operator_read on gfa_residence.handoff_dispatches for select
  using (exists (select 1 from gfa_residence.handoffs h
                 where h.id = handoff_dispatches.handoff_id
                   and h.residence_id is not null
                   and gfa_residence.operates_residence(h.residence_id)));
drop policy if exists hd_admin_read on gfa_residence.handoff_dispatches;
create policy hd_admin_read on gfa_residence.handoff_dispatches for select using (is_admin());

-- ---------------------------------------------------------------------------
-- 4. Table privileges (schema default privileges grant select/insert/update
--    to authenticated; tighten where the server is the only writer)
-- ---------------------------------------------------------------------------
-- the server-side writer (Edge Functions with the service role) needs the schema;
-- the expose migration granted usage only to anon and authenticated
grant usage on schema gfa_residence to service_role;

revoke all on gfa_residence.external_referral_disclosures from anon;
revoke update, delete on gfa_residence.external_referral_disclosures from authenticated;
grant select, insert on gfa_residence.external_referral_disclosures to authenticated;

revoke all on gfa_residence.handoffs from anon;
revoke delete on gfa_residence.handoffs from authenticated;
grant select, insert, update on gfa_residence.handoffs to authenticated;

revoke all on gfa_residence.handoff_dispatches from anon, authenticated;
grant select on gfa_residence.handoff_dispatches to authenticated;

revoke all on gfa_residence.handoff_sla_status from anon;
grant select on gfa_residence.handoff_sla_status to authenticated;

grant all on gfa_residence.external_referral_disclosures, gfa_residence.handoffs,
             gfa_residence.handoff_dispatches to service_role;
grant select on gfa_residence.handoff_sla_status to service_role;

-- ---------------------------------------------------------------------------
-- 5. Decision register: open items this gate depends on (never invented)
-- ---------------------------------------------------------------------------
insert into gfa_residence.decision_register (code, title, description, build_instruction) values
('GH-P1-D01', '42 CFR Part 2 § 2.32 redisclosure notice text',
 'The exact notice that must accompany every external disclosure of Part 2 information.',
 'Counsel supplies the verbatim notice as an active gh_documents version; disclosures reference it by redisclosure_notice_document_code. No notice text is drafted by the system.'),
('GH-P1-D02', 'On-call crisis roster, backup lead, and handoff role vocabulary',
 'Who receives warm handoffs (peer_navigator, housing_coordinator, volunteer_lead) and crisis escalations (on_call_lead, backup_on_call_lead), and how they are reached.',
 'Until resolved, handoffs are visible only to residence operators and admins, and delivery is staff_portal only. Ties to Gate 10 role vocabulary extension.'),
('GH-P1-D03', 'Applications received before the consent gate',
 'Rows submitted before this migration carry consent_general_intake = false because consent was not captured as a separate choice.',
 'Staff reconfirm consent at first contact (recorded with consent_text_version); leadership decides retention for applicants who decline or cannot be reached.'),
('GH-P1-D04', 'Reconcile intake consent with gfa_ui.consent_records',
 'The live gfa_ui.consent_records trail could not be inspected when this gate was written (live project paused).',
 'Compare columns and semantics; if it already models these consents, mirror application consent events into it instead of keeping two trails.'),
('GH-P1-D05', 'External referral consent path for applicants without an ROI',
 'Applicants disclose under application-level consent plus staff-recorded confirmation of the named recipient.',
 'Legal review: confirm this meets 42 CFR § 2.31 consent requirements, or require an executed written ROI before any applicant disclosure.')
on conflict (code) do nothing;

notify pgrst, 'reload schema';
