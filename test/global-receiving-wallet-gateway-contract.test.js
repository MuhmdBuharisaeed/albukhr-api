"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const {
  verifyMainnetU2APaymentDTO
} = require("../src/global-receiving-wallet-payment");

const root = path.resolve(__dirname, "..");
const wallet = "GDGFTZOSBYPEXBJFMLHG56RSWR23P4L2CJYZUTBFJQOHDI5XJIPBSYTY";
const expected = {
  paymentId: "payment-liq-001",
  projectCode: "MAITAGOGO",
  piUid: "pi-user-001",
  amount: 25,
  walletAddress: wallet,
  action: "add_liquidity"
};

function dto(overrides = {}) {
  return {
    identifier: expected.paymentId,
    amount: expected.amount,
    network: "Pi Network",
    direction: "user_to_app",
    user_uid: expected.piUid,
    to_address: wallet,
    metadata: {
      network: "mainnet",
      action: "add_liquidity",
      project_code: "MAITAGOGO"
    },
    status: {
      developer_approved: false,
      transaction_verified: false,
      developer_completed: false,
      cancelled: false,
      user_cancelled: false
    },
    ...overrides
  };
}

test("Internal Liquidity accepts exact Mainnet U2A DTO fields and recipient", () => {
  const result = verifyMainnetU2APaymentDTO(dto(), expected);
  assert.equal(result.status, "pending");
  assert.equal(result.recipient, wallet);
  assert.equal(result.senderUid, expected.piUid);
});

test("Internal Liquidity rejects recipient aliases and absent to_address", () => {
  const aliasOnly = dto({ to_address: undefined, recipient_address: wallet });
  assert.throws(() => verifyMainnetU2APaymentDTO(aliasOnly, expected), error => error.status === 403);
});

test("legacy approved liquidity payment can be rechecked before recipient becomes available", () => {
  const legacy = dto({
    to_address: undefined,
    status: { ...dto().status, developer_approved: true }
  });
  const result = verifyMainnetU2APaymentDTO(legacy, { ...expected, requireRecipient: false });
  assert.equal(result.status, "approved");
  assert.equal(result.recipient, "");
  assert.throws(() => verifyMainnetU2APaymentDTO(legacy, { ...expected, requireRecipient: true }));
});

test("Internal Liquidity rejects wrong payment identity, direction, network, and metadata", () => {
  for (const payment of [
    dto({ identifier: "different-payment" }),
    dto({ direction: "app_to_user" }),
    dto({ network: "Pi Testnet" }),
    dto({ user_uid: "other-pioneer" }),
    dto({ to_address: "GDIFFERENT" }),
    dto({ metadata: { network: "testnet", action: "add_liquidity", project_code: "MAITAGOGO" } }),
    dto({ metadata: { network: "mainnet", action: "investment", project_code: "MAITAGOGO" } }),
    dto({ metadata: { network: "mainnet", action: "add_liquidity", project_code: "OTHER" } })
  ]) {
    assert.throws(() => verifyMainnetU2APaymentDTO(payment, expected));
  }
});

test("Internal Liquidity requires all boolean status flags and rejects cancelled payments", () => {
  const missing = dto();
  delete missing.status.transaction_verified;
  assert.throws(() => verifyMainnetU2APaymentDTO(missing, expected), error => error.status === 502);
  assert.throws(() => verifyMainnetU2APaymentDTO(dto({ status: { ...dto().status, cancelled: true } }), expected), error => error.status === 409);
});

test("completed Internal Liquidity payment requires verified transaction and exact txid", () => {
  const completed = dto({
    status: {
      developer_approved: true,
      transaction_verified: true,
      developer_completed: true,
      cancelled: false,
      user_cancelled: false
    },
    transaction: { verified: true, txid: "pi-mainnet-tx-001" }
  });
  const result = verifyMainnetU2APaymentDTO(completed, { ...expected, requireApproved: true, requireCompleted: true, txid: "pi-mainnet-tx-001" });
  assert.equal(result.status, "completed");
  assert.equal(result.transactionId, "pi-mainnet-tx-001");
  assert.throws(() => verifyMainnetU2APaymentDTO({ ...completed, transaction: { verified: false, txid: "pi-mainnet-tx-001" } }, { ...expected, requireCompleted: true }));
  assert.throws(() => verifyMainnetU2APaymentDTO(completed, { ...expected, requireCompleted: true, txid: "different-txid" }));
});

test("all three existing U2A gateway routes use immutable bindings and no recipient aliases", () => {
  const core = fs.readFileSync(path.join(root, "src/financial-gateway.js"), "utf8");
  const internal = fs.readFileSync(path.join(root, "src/internal-investment-gateway.js"), "utf8");
  const liquidity = fs.readFileSync(path.join(root, "src/internal-liquidity-gateway.js"), "utf8");
  for (const source of [core, internal, liquidity]) {
    assert.match(source, /getMainnetReceivingWalletPaymentBinding\(supabase, context\)/);
    assert.match(source, /resolveMainnetReceivingWallet\(supabase\)/);
    assert.match(source, /bindMainnetReceivingWalletPayment\(supabase,/);
    assert.match(source, /binding\?\.walletAddress/);
  }
  assert.match(liquidity, /verifyMainnetU2APaymentDTO/);
  assert.doesNotMatch(liquidity, /recipient_address|transaction\?\.to_address|from_uid|sender_uid/);
});

test("Core financial and withdrawal routes remain mounted", () => {
  const core = fs.readFileSync(path.join(root, "src/financial-gateway.js"), "utf8");
  for (const route of [
    'router.post("/api/pi-payment-approve",',
    'router.post("/api/pi-payment-complete",',
    'router.get("/api/my-stakes",',
    'router.get("/api/my-withdrawals",',
    'router.post("/api/withdrawal-request",',
    'router.post("/api/pay-withdrawal",'
  ]) assert.ok(core.includes(route), `missing route ${route}`);
  assert.match(core, /executeSharedA2UPayout\(withdrawalRequestId\)/);
  assert.match(core, /router\.use\(a2uReconciliationRouter\)/);
});

test("Internal project workflows remain separately scoped", () => {
  const internal = fs.readFileSync(path.join(root, "src/internal-investment-gateway.js"), "utf8");
  const liquidity = fs.readFileSync(path.join(root, "src/internal-liquidity-gateway.js"), "utf8");
  assert.match(internal, /project_type[\s\S]*?"internal"/);
  assert.match(internal, /create_internal_stake_from_completed_payment/);
  assert.match(liquidity, /settle_internal_project_liquidity_payment/);
  assert.match(liquidity, /get_internal_project_liquidity_workspace/);
  assert.match(liquidity, /assertServerAuthoritativeLiquidityAmount/);
});

test("Core Liquidity U2A is mounted additively beside Core investment", () => {
  const financial = fs.readFileSync(path.join(root, "src/financial-gateway.js"), "utf8");
  const liquidity = fs.readFileSync(path.join(root, "src/core-liquidity-gateway.js"), "utf8");
  assert.match(financial, /require\("\.\/core-liquidity-gateway"\)/);
  assert.match(financial, /CORE_LIQUIDITY_U2A_ENABLED/);
  assert.match(financial, /if \(coreLiquidityU2aEnabled\) \{/);
  assert.match(financial, /router\.use\(coreLiquidityGatewayRouter\)/);
  for (const route of [
    'router.get("/api/core-liquidity-workspace",',
    'router.get("/api/core-liquidity-history",',
    'router.post("/api/core-liquidity-approve",',
    'router.post("/api/core-liquidity-complete",'
  ]) assert.ok(liquidity.includes(route), `missing Core liquidity route ${route}`);
  assert.match(liquidity, /resolveMainnetReceivingWallet/);
  assert.match(liquidity, /bindMainnetReceivingWalletPayment/);
  assert.match(liquidity, /getMainnetReceivingWalletPaymentBinding/);
  assert.match(liquidity, /verifyMainnetU2APaymentDTO/);
  assert.match(liquidity, /settle_project_liquidity_payment/);
});

test("Core Liquidity is ledger-only and never creates a stake", () => {
  const liquidity = fs.readFileSync(path.join(root, "src/core-liquidity-gateway.js"), "utf8");
  assert.match(liquidity, /accounting_effect: "core_liquidity_only"/);
  assert.match(liquidity, /stake_created: false/);
  assert.doesNotMatch(liquidity, /create_stake_from_completed_payment|create_internal_stake_from_completed_payment|INSERT INTO public\.stakes/i);
});

test("new Core Liquidity payments fail closed without an immutable binding", () => {
  const liquidity = fs.readFileSync(path.join(root, "src/core-liquidity-gateway.js"), "utf8");
  const migration = fs.readFileSync(path.join(root, "migrations/mainnet_core_liquidity_global_wallet_binding_settlement_v1.sql"), "utf8");
  const actionGuard = fs.readFileSync(path.join(root, "migrations/mainnet_core_liquidity_binding_action_and_treasury_alignment_guard_v1.sql"), "utf8");
  assert.match(liquidity, /A new Core liquidity payment must be bound to the active Mainnet global receiving wallet/i);
  assert.match(liquidity, /require_global_receiving_wallet_binding: true/);
  assert.match(migration, /require_global_receiving_wallet_binding/);
  assert.match(migration, /global_receiving_wallet_payment_bindings/);
  assert.match(migration, /v_binding\.wallet_address/);
  assert.match(actionGuard, /v_binding\.action <> 'add_liquidity'/);
  assert.match(actionGuard, /CORE_LIQUIDITY_V1/);
});

test("Core liquidity settlement does not auto-activate an approved project", () => {
  const migration = fs.readFileSync(path.join(root, "migrations/mainnet_core_liquidity_global_wallet_binding_settlement_v1.sql"), "utf8");
  assert.match(migration, /project_status_unchanged/);
  assert.match(migration, /stake_created/);
  assert.doesNotMatch(migration, /UPDATE public\.projects\s+SET status\s*=\s*'active'/i);
});

test("in-flight Core Liquidity bindings remain valid across receiver rotation", () => {
  const rotationCompat = fs.readFileSync(path.join(root, "migrations/mainnet_core_liquidity_binding_rotation_compat_v1.sql"), "utf8");
  const liquidity = fs.readFileSync(path.join(root, "src/core-liquidity-gateway.js"), "utf8");
  // Assert the actual applied migration logic: it removes only the comparison
  // against the current treasury wallet, so the immutable bound wallet remains
  // authoritative for an already-approved in-flight payment.
  assert.match(rotationCompat, /v_old text := \$old\$[\s\S]*v_treasury\.treasury_wallet[\s\S]*v_binding\.wallet_address/);
  assert.match(rotationCompat, /v_definition := pg_catalog\.replace\(v_definition, v_old, ''\)/);
  assert.match(liquidity, /binding\.walletAddress/);
  assert.doesNotMatch(liquidity, /Treasury no longer matches this payment's immutable receiving-wallet binding/);
});
