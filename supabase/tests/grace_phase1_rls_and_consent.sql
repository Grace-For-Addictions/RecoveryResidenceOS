-- ============================================================================
-- Grace Phase 1 — RLS, consent, and handoff verification.
--
-- Runs inside ONE transaction and ROLLS BACK at the end: nothing it creates
-- survives. Every person, ID, phone number, and summary below is synthetic.
-- Run only against a throwaway database (scripts/test-db.sh), never against a
-- live Supabase project.
--
-- Any failed expectation raises an exception, which aborts the transaction and
-- makes psql exit non-zero (ON_ERROR_STOP).
-- ============================================================================
\set ON_ERROR_STOP on
begin;

-- ---------------------------------------------------------------------------
-- Test helpers (live only inside this transaction)
-- ---------------------------------------------------------------------------
create schema test_helpers;
grant usage on schema test_helpers to anon, authenticated, service_role;

create function test_helpers.expect_ok(p_sql text, p_label text) returns void
language plpgsql as $$
begin
  execute p_sql;
  raise notice 'PASS %', p_label;
exception when others then
  raise exception 'FAIL %: expected success, got: %', p_label, sqlerrm;
end $$;

create function test_helpers.expect_blocked(p_sql text, p_label text, p_reason text default null) returns void
language plpgsql as $$
declare v_blocked boolean := false; v_msg text;
begin
  begin
    execute p_sql;
  exception when others then
    v_blocked := true; v_msg := sqlerrm;
  end;
  if not v_blocked then
    raise exception 'FAIL %: statement succeeded but must be blocked', p_label;
  end if;
  if p_reason is not null and v_msg !~* p_reason then
    raise exception 'FAIL %: blocked for an unexpected reason: %', p_label, v_msg;
  end if;
  raise notice 'PASS % (blocked: %)', p_label, left(v_msg, 100);
end $$;

-- p_sql must return a single integer
create function test_helpers.expect_count(p_sql text, p_expected int, p_label text) returns void
language plpgsql as $$
declare v int;
begin
  execute p_sql into v;
  if v is distinct from p_expected then
    raise exception 'FAIL %: expected %, got %', p_label, p_expected, v;
  end if;
  raise notice 'PASS % (= %)', p_label, v;
end $$;

-- reading must either be refused or return nothing
create function test_helpers.expect_no_read(p_sql text, p_label text) returns void
language plpgsql as $$
declare v int;
begin
  begin
    execute p_sql into v;
  exception when insufficient_privilege then
    raise notice 'PASS % (permission denied)', p_label; return;
  end;
  if coalesce(v, 0) <> 0 then
    raise exception 'FAIL %: % row(s) visible', p_label, v;
  end if;
  raise notice 'PASS % (0 rows visible)', p_label;
end $$;

grant execute on all functions in schema test_helpers to anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Synthetic fixtures (as the migration owner)
-- ---------------------------------------------------------------------------
insert into public.app_users (user_id, role) values
  ('00000000-0000-4000-8000-00000000000a', 'admin');

insert into gfa_ui.participant_profiles (id, user_id) values
  ('10000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-0000000000c1'),
  ('10000000-0000-4000-8000-0000000000c2', '00000000-0000-4000-8000-0000000000c2');

insert into gfa_residence.providers (id, name) values
  ('20000000-0000-4000-8000-000000000001', 'Test Provider One'),
  ('20000000-0000-4000-8000-000000000002', 'Test Provider Two');
insert into gfa_residence.provider_members (provider_id, user_id, role) values
  ('20000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-0000000000b1', 'operator'),
  ('20000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-0000000000b2', 'operator');
insert into gfa_residence.residences (id, provider_id, name) values
  ('30000000-0000-4000-8000-000000000001', '20000000-0000-4000-8000-000000000001', 'Test Residence One'),
  ('30000000-0000-4000-8000-000000000002', '20000000-0000-4000-8000-000000000002', 'Test Residence Two');

-- ROIs for resident 1: one executed for "Partner Clinic", one revoked
insert into gfa_residence.releases_of_information
  (id, resident_id, residence_id, recipient_name, recipient_agency, purpose, categories, executed_at, entered_by)
values
  ('40000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-0000000000c1',
   '30000000-0000-4000-8000-000000000001', 'Partner Clinic', null, 'Coordinate outpatient care',
   '["external_referral"]', now() - interval '1 day', '00000000-0000-4000-8000-0000000000c1'),
  ('40000000-0000-4000-8000-000000000002', '10000000-0000-4000-8000-0000000000c1',
   '30000000-0000-4000-8000-000000000001', 'Other Agency', null, 'Benefits support',
   '["external_referral"]', now() - interval '2 days', '00000000-0000-4000-8000-0000000000c1');
update gfa_residence.releases_of_information
   set revoked_at = now(), revocation_reason = 'Person withdrew consent'
 where id = '40000000-0000-4000-8000-000000000002';

-- Applications created by staff for the disclosure tests (consent recorded)
insert into gfa_residence.applications
  (id, residence_id, full_name, phone, signature_name, certified,
   consent_general_intake, consent_external_referral, consent_text_version)
values
  ('50000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000001',
   'Synthetic Applicant NoShare', '000-000-0001', 'Synthetic Applicant NoShare', true, true, false, 'test-v1'),
  ('50000000-0000-4000-8000-000000000002', '30000000-0000-4000-8000-000000000001',
   'Synthetic Applicant Share', '000-000-0002', 'Synthetic Applicant Share', true, true, true, 'test-v1');

-- ===========================================================================
-- A. Consent gate on public applications (anon)
-- ===========================================================================
select set_config('request.jwt.claims', '{}', true);
set local role anon;

select test_helpers.expect_blocked($q$
  insert into gfa_residence.applications (residence_id, full_name, phone, signature_name, certified)
  values ('30000000-0000-4000-8000-000000000001', 'Synthetic Person', '000-000-0003', 'Synthetic Person', true)
$q$, 'A1 application without intake consent is not stored');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.applications (residence_id, full_name, phone, signature_name, certified, consent_general_intake)
  values ('30000000-0000-4000-8000-000000000001', 'Synthetic Person', '000-000-0003', 'Synthetic Person', true, true)
$q$, 'A2 consent without a consent_text_version is not stored', 'consent_text_version');

select test_helpers.expect_ok($q$
  insert into gfa_residence.applications (residence_id, full_name, phone, signature_name, certified,
    consent_general_intake, consent_text_version, idempotency_key, substances, moud_prescribed)
  values ('30000000-0000-4000-8000-000000000001', 'Synthetic Person', '000-000-0003', 'Synthetic Person', true,
    true, 'test-v1', 'idem-app-anon-0001', 'synthetic', true)
$q$, 'A3 consented application is stored');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.applications (residence_id, full_name, phone, signature_name, certified,
    consent_general_intake, consent_text_version, idempotency_key)
  values ('30000000-0000-4000-8000-000000000001', 'Synthetic Person', '000-000-0003', 'Synthetic Person', true,
    true, 'test-v1', 'idem-app-anon-0001')
$q$, 'A4 retried submission with the same Idempotency-Key creates no duplicate', 'duplicate key|unique');

select test_helpers.expect_no_read($q$ select count(*)::int from gfa_residence.applications $q$,
  'A5 the public cannot read applications back');

reset role;

select test_helpers.expect_count($q$
  select count(*)::int from gfa_residence.applications
  where idempotency_key = 'idem-app-anon-0001' and consent_recorded_at is not null and entered_by is null and entry_mode = 'self'
$q$, 1, 'A6 consent time and provenance are server-set');

select test_helpers.expect_count($q$
  select count(*)::int from gfa_residence.residence_audit_log
  where subject_table = 'applications'
    and (detail - array['consent_general_intake','consent_external_referral','consent_text_version',
                        'submission_channel','entry_mode']) <> '{}'::jsonb
$q$, 0, 'A7 application audit rows carry consent facts only (no names, contacts, or recovery answers)');

-- ===========================================================================
-- B. Audit log cannot be forged or altered
-- ===========================================================================
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000b1","role":"authenticated"}', true);
set local role authenticated;

select test_helpers.expect_blocked($q$
  insert into gfa_residence.residence_audit_log (event_type, subject_table) values ('forged_event', 'applications')
$q$, 'B1 a signed-in user cannot write audit rows directly');

reset role;
select test_helpers.expect_blocked($q$ update gfa_residence.residence_audit_log set event_type = 'edited' $q$,
  'B2 audit rows cannot be edited, even by the owner', 'append-only');
select test_helpers.expect_blocked($q$ delete from gfa_residence.residence_audit_log $q$,
  'B3 audit rows cannot be deleted, even by the owner', 'append-only');

-- ===========================================================================
-- C. Staff see only their own residence's applications
-- ===========================================================================
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000b1","role":"authenticated"}', true);
set local role authenticated;
select test_helpers.expect_count($q$
  select count(*)::int from gfa_residence.applications where residence_id = '30000000-0000-4000-8000-000000000001'
$q$, 3, 'C1 residence operator sees their residence applications');
reset role;

select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000b2","role":"authenticated"}', true);
set local role authenticated;
select test_helpers.expect_no_read($q$
  select count(*)::int from gfa_residence.applications where residence_id = '30000000-0000-4000-8000-000000000001'
$q$, 'C2 another provider''s operator cannot see them');
select test_helpers.expect_blocked($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, application_id, recipient_name, purpose, categories, consent_basis,
     applicant_confirmed_recipient_at, redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-x-0001', '30000000-0000-4000-8000-000000000001', '50000000-0000-4000-8000-000000000002',
     'Partner Clinic', 'Referral', '["contact_info"]', 'application_consent', now(), 'GH-DOC-PART2-NOTICE', true)
$q$, 'C3 another provider''s operator cannot disclose for this residence');
reset role;

-- ===========================================================================
-- D. External referral disclosures (42 CFR Part 2 § 2.32)
-- ===========================================================================
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000b1","role":"authenticated"}', true);
set local role authenticated;

select test_helpers.expect_blocked($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, application_id, recipient_name, purpose, categories, consent_basis,
     applicant_confirmed_recipient_at, redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0001', '30000000-0000-4000-8000-000000000001', '50000000-0000-4000-8000-000000000001',
     'Partner Clinic', 'Referral', '["contact_info"]', 'application_consent', now(), 'GH-DOC-PART2-NOTICE', true)
$q$, 'D1 applicant who declined external referral cannot be shared', 'not consented');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, application_id, recipient_name, purpose, categories, consent_basis,
     redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0002', '30000000-0000-4000-8000-000000000001', '50000000-0000-4000-8000-000000000002',
     'Partner Clinic', 'Referral', '["contact_info"]', 'application_consent', 'GH-DOC-PART2-NOTICE', true)
$q$, 'D2 applicant share needs confirmation of the named recipient', 'erd_basis_matches_subject');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, application_id, recipient_name, purpose, categories, consent_basis,
     applicant_confirmed_recipient_at, redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0003', '30000000-0000-4000-8000-000000000001', '50000000-0000-4000-8000-000000000002',
     'Partner Clinic', 'Referral', '["contact_info"]', 'application_consent', now(), 'GH-DOC-PART2-NOTICE', false)
$q$, 'D3 no disclosure without the § 2.32 redisclosure notice attached', 'redisclosure_notice_attached');

select test_helpers.expect_ok($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, application_id, recipient_name, purpose, categories, consent_basis,
     applicant_confirmed_recipient_at, redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0004', '30000000-0000-4000-8000-000000000001', '50000000-0000-4000-8000-000000000002',
     'Partner Clinic', 'Referral', '["contact_info"]', 'application_consent', now(), 'GH-DOC-PART2-NOTICE', true)
$q$, 'D4 consented applicant share with notice is recorded');

select test_helpers.expect_ok($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, resident_id, recipient_name, purpose, categories, consent_basis, roi_id,
     redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0005', '30000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-0000000000c1',
     'Partner Clinic', 'Care coordination', '["attendance"]', 'executed_roi', '40000000-0000-4000-8000-000000000001',
     'GH-DOC-PART2-NOTICE', true)
$q$, 'D5 resident share under an executed ROI naming this recipient is recorded');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, resident_id, recipient_name, purpose, categories, consent_basis, roi_id,
     redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0006', '30000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-0000000000c1',
     'Somewhere Else', 'Care coordination', '["attendance"]', 'executed_roi', '40000000-0000-4000-8000-000000000001',
     'GH-DOC-PART2-NOTICE', true)
$q$, 'D6 an ROI for one recipient does not cover a different recipient', 'no executed');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, resident_id, recipient_name, purpose, categories, consent_basis, roi_id,
     redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0007', '30000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-0000000000c1',
     'Other Agency', 'Benefits support', '["attendance"]', 'executed_roi', '40000000-0000-4000-8000-000000000002',
     'GH-DOC-PART2-NOTICE', true)
$q$, 'D7 a revoked ROI cannot be used', 'no executed');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, resident_id, recipient_name, purpose, categories, consent_basis, roi_id,
     redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0008', '30000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-0000000000c2',
     'Partner Clinic', 'Care coordination', '["attendance"]', 'executed_roi', '40000000-0000-4000-8000-000000000001',
     'GH-DOC-PART2-NOTICE', true)
$q$, 'D8 one person''s ROI cannot authorize sharing another person''s information', 'does not belong');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.external_referral_disclosures
    (idempotency_key, residence_id, resident_id, recipient_name, purpose, categories, consent_basis, roi_id,
     redisclosure_notice_document_code, redisclosure_notice_attached)
  values ('idem-erd-0005', '30000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-0000000000c1',
     'Partner Clinic', 'Care coordination', '["attendance"]', 'executed_roi', '40000000-0000-4000-8000-000000000001',
     'GH-DOC-PART2-NOTICE', true)
$q$, 'D9 a retried disclosure with the same Idempotency-Key is not duplicated', 'duplicate key|unique');

select test_helpers.expect_blocked($q$
  update gfa_residence.external_referral_disclosures set recipient_name = 'Edited' where idempotency_key = 'idem-erd-0005'
$q$, 'D10 staff cannot edit a disclosure record');
reset role;

set local role service_role;
select test_helpers.expect_blocked($q$
  delete from gfa_residence.external_referral_disclosures where idempotency_key = 'idem-erd-0005'
$q$, 'D11 even the server cannot delete a disclosure record', 'permanent record');
reset role;

select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000c1","role":"authenticated"}', true);
set local role authenticated;
select test_helpers.expect_count($q$ select count(*)::int from gfa_residence.external_referral_disclosures $q$,
  1, 'D12 a resident can see who their own information was shared with');
reset role;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000c2","role":"authenticated"}', true);
set local role authenticated;
select test_helpers.expect_no_read($q$ select count(*)::int from gfa_residence.external_referral_disclosures $q$,
  'D13 and cannot see anyone else''s');
reset role;

-- ===========================================================================
-- E. Crisis escalation: 988 must actually have been delivered
-- ===========================================================================
set local role service_role;
select set_config('request.jwt.claims', '{"role":"service_role"}', true);

select test_helpers.expect_blocked($q$
  insert into gfa_residence.handoffs (idempotency_key, mode, target_role, residence_id, participant_id, channel, crisis_tier)
  values ('idem-ho-0001', 'crisis_protocol', 'on_call_lead', '30000000-0000-4000-8000-000000000001',
          '10000000-0000-4000-8000-0000000000c1', 'phone_voice', 4)
$q$, 'E1 crisis record without proof that 988 was delivered is refused', 'handoff_crisis_requires_988');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.handoffs (idempotency_key, mode, target_role, residence_id, channel, crisis_tier,
    resource_988_delivered_at, resource_988_message_ref)
  values ('idem-ho-0002', 'crisis_protocol', 'peer_navigator', '30000000-0000-4000-8000-000000000001',
          'phone_voice', 4, now(), 'msg-synthetic-0001')
$q$, 'E2 crisis escalations route to the on-call lead, not a routine queue', 'handoff_crisis_requires_988');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.handoffs (idempotency_key, mode, target_role, residence_id, channel, crisis_tier,
    resource_988_delivered_at, resource_988_message_ref, approved_summary)
  values ('idem-ho-0003', 'crisis_protocol', 'on_call_lead', '30000000-0000-4000-8000-000000000001',
          'phone_voice', 4, now(), 'msg-synthetic-0002', 'Synthetic summary')
$q$, 'E3 no summary is stored without consent or a § 2.51 medical emergency', 'handoff_summary_requires_basis');

select test_helpers.expect_ok($q$
  insert into gfa_residence.handoffs (id, idempotency_key, mode, target_role, residence_id, participant_id, channel,
    crisis_tier, resource_988_delivered_at, resource_988_message_ref, part2_medical_emergency, approved_summary)
  values ('60000000-0000-4000-8000-000000000001', 'idem-ho-0004', 'crisis_protocol', 'on_call_lead',
          '30000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-0000000000c1', 'phone_voice',
          4, now(), 'msg-synthetic-0003', true, 'Synthetic summary for test only')
$q$, 'E4 crisis escalation with delivered 988 is recorded');

select test_helpers.expect_count($q$
  select count(*)::int from gfa_residence.handoff_dispatches
  where handoff_id = '60000000-0000-4000-8000-000000000001' and status = 'pending' and channel = 'staff_portal'
    and payload ? 'portal_path' and not (payload ? 'approved_summary')
$q$, 1, 'E5 alert is queued for delivery the moment the escalation exists, without the summary');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.handoff_dispatches (handoff_id, channel, recipient_role, payload)
  values ('60000000-0000-4000-8000-000000000001', 'sms', 'on_call_lead',
          '{"handoff_id":"60000000-0000-4000-8000-000000000001","phone":"000-000-0009"}')
$q$, 'E6 alert payloads cannot carry personal details (routing fields only)', 'dispatch_payload_routing_only');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.handoffs (idempotency_key, mode, target_role, residence_id, participant_id, channel,
    crisis_tier, resource_988_delivered_at, resource_988_message_ref)
  values ('idem-ho-0004', 'crisis_protocol', 'on_call_lead', '30000000-0000-4000-8000-000000000001',
          '10000000-0000-4000-8000-0000000000c1', 'phone_voice', 4, now(), 'msg-synthetic-0003')
$q$, 'E7 a retried escalation with the same Idempotency-Key is not duplicated', 'duplicate key|unique');

-- an older warm handoff nobody picked up (for the SLA watchdog test)
select test_helpers.expect_ok($q$
  insert into gfa_residence.handoffs (id, idempotency_key, mode, target_role, residence_id, channel, created_at)
  values ('60000000-0000-4000-8000-000000000002', 'idem-ho-0005', 'warm_handoff', 'housing_coordinator',
          '30000000-0000-4000-8000-000000000001', 'web_chat', now() - interval '10 minutes')
$q$, 'E8 server records a warm handoff');

select test_helpers.expect_blocked($q$
  delete from gfa_residence.handoffs where id = '60000000-0000-4000-8000-000000000002'
$q$, 'E9 handoff records are never deleted, even by the server', 'never deleted');
reset role;

-- ===========================================================================
-- F. People may ask for a person themselves — but not raise crisis records
-- ===========================================================================
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000c1","role":"authenticated"}', true);
set local role authenticated;

select test_helpers.expect_ok($q$
  insert into gfa_residence.handoffs (idempotency_key, mode, target_role, residence_id, participant_id, channel, entry_mode)
  values ('idem-ho-0006', 'warm_handoff', 'peer_navigator', '30000000-0000-4000-8000-000000000001',
          '10000000-0000-4000-8000-0000000000c1', 'web_chat', 'self')
$q$, 'F1 a person can request a warm handoff for themselves');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.handoffs (idempotency_key, mode, target_role, residence_id, participant_id, channel,
    entry_mode, crisis_tier, resource_988_delivered_at, resource_988_message_ref)
  values ('idem-ho-0007', 'crisis_protocol', 'on_call_lead', '30000000-0000-4000-8000-000000000001',
          '10000000-0000-4000-8000-0000000000c1', 'web_chat', 'self', 4, now(), 'client-claimed')
$q$, 'F2 a client cannot self-report 988 delivery to create a crisis record');

select test_helpers.expect_blocked($q$
  insert into gfa_residence.handoffs (idempotency_key, mode, target_role, residence_id, participant_id, channel, entry_mode)
  values ('idem-ho-0008', 'warm_handoff', 'peer_navigator', '30000000-0000-4000-8000-000000000001',
          '10000000-0000-4000-8000-0000000000c2', 'web_chat', 'self')
$q$, 'F3 a person cannot file a handoff in someone else''s name');

select test_helpers.expect_count($q$
  with u as (update gfa_residence.handoffs set status = 'resolved' returning 1) select count(*)::int from u
$q$, 0, 'F4 a person cannot change handoff status');

select test_helpers.expect_count($q$ select count(*)::int from gfa_residence.handoffs $q$,
  2, 'F5 a person can see handoffs about themselves');
reset role;

select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000c2","role":"authenticated"}', true);
set local role authenticated;
select test_helpers.expect_no_read($q$ select count(*)::int from gfa_residence.handoffs $q$,
  'F6 and nobody else''s');
reset role;

-- ===========================================================================
-- G. Staff response lifecycle
-- ===========================================================================
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000b2","role":"authenticated"}', true);
set local role authenticated;
select test_helpers.expect_no_read($q$ select count(*)::int from gfa_residence.handoffs $q$,
  'G1 another provider''s operator cannot see this residence''s handoffs');
select test_helpers.expect_no_read($q$ select count(*)::int from gfa_residence.handoff_dispatches $q$,
  'G2 or its alert queue');
reset role;

select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000b1","role":"authenticated"}', true);
set local role authenticated;

select test_helpers.expect_blocked($q$
  update gfa_residence.handoffs set approved_summary = 'Rewritten' where id = '60000000-0000-4000-8000-000000000001'
$q$, 'G3 what was requested cannot be rewritten after the fact', 'immutable');

select test_helpers.expect_blocked($q$
  update gfa_residence.handoffs set status = 'cancelled' where id = '60000000-0000-4000-8000-000000000001'
$q$, 'G4 a crisis escalation cannot be cancelled', 'cannot be cancelled');

select test_helpers.expect_blocked($q$
  update gfa_residence.handoffs set status = 'resolved' where id = '60000000-0000-4000-8000-000000000001'
$q$, 'G5 a handoff cannot be resolved without being acknowledged', 'Invalid handoff status transition');

select test_helpers.expect_ok($q$
  update gfa_residence.handoffs set status = 'acknowledged' where id = '60000000-0000-4000-8000-000000000001'
$q$, 'G6 residence staff acknowledge the escalation');

select test_helpers.expect_count($q$
  select count(*)::int from gfa_residence.handoffs
  where id = '60000000-0000-4000-8000-000000000001'
    and acknowledged_by = '00000000-0000-4000-8000-0000000000b1' and acknowledged_at is not null
$q$, 1, 'G7 acknowledgement records who and when (server-set)');

select test_helpers.expect_blocked($q$ select gfa_residence.escalate_overdue_handoffs() $q$,
  'G8 staff accounts cannot run the escalation watchdog', 'permission denied');
reset role;

-- ===========================================================================
-- H. < 5 minute SLA watchdog
-- ===========================================================================
set local role service_role;
select test_helpers.expect_count($q$ select count(*)::int from gfa_residence.escalate_overdue_handoffs() $q$,
  1, 'H1 only the overdue, unacknowledged handoff is escalated');
reset role;

select test_helpers.expect_count($q$
  select count(*)::int from gfa_residence.handoffs h
  join gfa_residence.handoff_dispatches d on d.handoff_id = h.id and d.recipient_role = 'backup_on_call_lead'
  where h.id = '60000000-0000-4000-8000-000000000002' and h.status = 'escalated_backup' and h.escalated_at is not null
$q$, 1, 'H2 overdue handoff moves to the backup lead and is re-queued for delivery');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-0000000000b1","role":"authenticated"}', true);
set local role authenticated;
select test_helpers.expect_count($q$
  select count(*)::int from gfa_residence.handoff_sla_status
  where id = '60000000-0000-4000-8000-000000000002' and sla_breached
$q$, 1, 'H3 staff dashboard view shows the SLA breach');
reset role;

select test_helpers.expect_count($q$
  select count(*)::int from gfa_residence.residence_audit_log
  where subject_table = 'handoffs' and detail ? 'approved_summary'
$q$, 0, 'H4 handoff audit rows never contain the summary text');

do $$ begin raise notice 'ALL GRACE PHASE 1 CHECKS PASSED (rolling back; nothing persisted)'; end $$;
rollback;
