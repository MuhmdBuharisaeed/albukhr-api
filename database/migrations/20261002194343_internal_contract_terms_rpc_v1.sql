create function albukhr_security.get_internal_contract_terms_v2(p_project_id uuid,p_network text)
returns jsonb language sql stable security definer
set search_path=albukhr_security,public,pg_catalog
as $f$
select jsonb_build_object('success',true,'network','mainnet','project_id',p.id,'project_code',p.project_code,'project_type',p.project_type,'status',p.status,
'terms',coalesce((select jsonb_agg(jsonb_build_object('term_version_id',tv.id,'term_key',tv.term_key,'version_number',tv.version_number,'duration_days',tv.duration_days,'min_stake',tv.min_stake,'max_stake',tv.max_stake,'reward_model',tv.reward_model,'reward_rate',tv.reward_rate,'reward_definition',tv.reward_definition,'disclosure_version',tv.disclosure_version,'consent_version',tv.consent_version,'effective_from',tv.effective_from,'effective_until',tv.effective_until) order by tv.duration_days,tv.version_number desc)
from public.project_staking_term_versions tv where tv.project_id=p.id and tv.project_code=p.project_code and tv.network='mainnet' and tv.term_status='published' and tv.effective_from<=now() and (tv.effective_until is null or tv.effective_until>now())),'[]'::jsonb))
from public.projects p where p.id=p_project_id and p.network='mainnet' and p.project_type='internal' and lower(trim(coalesce(p_network,'')))='mainnet' and p.status in ('approved','active');
$f$;
