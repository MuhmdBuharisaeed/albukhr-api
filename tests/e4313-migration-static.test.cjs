const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migrationPath = path.join(__dirname, '..', 'database', 'migrations', '20261128234126_external_owner_auth_binding_mainnet_v1.sql');
const sql = fs.readFileSync(migrationPath, 'utf8');

test('applied migration is a single atomic Mainnet-only transaction', () => {
  assert.equal((sql.match(/^BEGIN;\s*$/gm) || []).length, 1);
  assert.equal((sql.match(/^COMMIT;\s*$/gm) || []).length, 1);
  assert.equal(sql.includes('testnet'), false);
  assert.equal((sql.match(/\$function\$/g) || []).length % 2, 0);
  assert.equal(sql.includes('DROP TABLE'), false);
});

test('Owner Auth schema consists of isolated tables with no browser table grants', () => {
  assert.equal((sql.match(/CREATE TABLE IF NOT EXISTS/g) || []).length, 3);
  assert.match(sql, /ENABLE ROW LEVEL SECURITY/);
  assert.match(sql, /FORCE ROW LEVEL SECURITY/);
  assert.match(sql, /REVOKE ALL ON TABLE[\s\S]*FROM PUBLIC, anon, authenticated, service_role/);
});

test('challenge completion requires the exact initiating Auth session', () => {
  assert.match(sql, /source_auth_session_id uuid NOT NULL/);
  assert.match(sql, /source_auth_session_id <> p_auth_session_id/);
  assert.doesNotMatch(sql, /REFERENCES auth\.sessions\s*\(/i);
});

test('funding submission independently reconciles line values and approved funding target', () => {
  assert.match(sql, /i\.line_total = i\.quantity \* i\.unit_cost/);
  assert.match(sql, /v_plan\.declared_capital_requirement IS DISTINCT FROM v_app\.funding_required/);
  assert.match(sql, /v_computed_itemized_total IS DISTINCT FROM v_app\.funding_required/);
  assert.match(sql, /upper\(COALESCE\(v_app\.funding_asset, ''\)\) <> 'PI'/);
});

test('latest Due Diligence and Risk rows are locked before status validation', () => {
  assert.match(sql, /ORDER BY d\.version_number DESC, d\.created_at DESC\s+LIMIT 1\s+FOR UPDATE/);
  assert.match(sql, /ORDER BY r\.version_number DESC, r\.created_at DESC\s+LIMIT 1\s+FOR UPDATE/);
});

test('binding suspend, revoke and rebind authorization require single active Super Admin AAL2', () => {
  for (const fn of [
    'suspend_external_owner_auth_binding',
    'revoke_external_owner_auth_binding',
    'authorize_external_owner_auth_rebinding'
  ]) {
    const at = sql.indexOf(`FUNCTION albukhr_security.${fn}`);
    assert.notEqual(at, -1, `${fn} must exist`);
    const chunk = sql.slice(at, sql.indexOf('$function$;', at) + '$function$;'.length);
    assert.match(chunk, /_assert_single_active_super_admin_aal2\(\)/);
    assert.match(chunk, /length\(btrim\(COALESCE\(p_reason, ''\)\)\) < 10/);
  }
});

test('legacy browser submission RPC is revoked', () => {
  assert.match(sql, /REVOKE ALL ON FUNCTION public\.gateway_submit_my_external_funding_plan\(text, uuid, text\)\s+FROM PUBLIC, anon, authenticated, service_role/);
});
