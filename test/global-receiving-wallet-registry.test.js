"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  resolveActiveGlobalReceivingWallet,
  bindGlobalReceivingWalletPayment,
  getGlobalReceivingWalletPaymentBinding,
  assertPaymentMatchesGlobalReceivingBinding
} = require("../src/global-receiving-wallet-registry");

const registry = {
  success: true,
  network: "mainnet",
  asset_code: "PI",
  purpose_code: "pi_u2a_receiving",
  registry_id: "a10f8c92-5c4d-4b2f-8a61-3a0a54b31d90",
  wallet_address: "GABCDEFGHIJKLMNOPQRSTUVWXYZ234567ABCDEFGHIJKLMNOPQRSTUV",
  version_number: 4,
  status: "active"
};

const paymentInput = {
  paymentId: "pi-payment-001",
  projectType: "core",
  projectId: "b20f8c92-5c4d-4b2f-8a61-3a0a54b31d91",
  piUid: "pi-user-001",
  amount: 12.5,
  action: "core_investment"
};

function mockClient(handler) {
  return { rpc: async (name, args) => handler(name, args) };
}

test("resolver returns only a valid active Mainnet PI U2A registry record", async () => {
  const client = mockClient(async (name) => {
    assert.equal(name, "resolve_global_receiving_wallet_service_v1");
    return { data: registry, error: null };
  });
  const actual = await resolveActiveGlobalReceivingWallet(client);
  assert.equal(actual.registry_id, registry.registry_id);
  assert.equal(actual.version_number, 4);
  assert.equal(actual.wallet_address, registry.wallet_address);
});

test("resolver fails closed when no active wallet is registered", async () => {
  const client = mockClient(async () => ({ data: null, error: { code: "P0002" } }));
  await assert.rejects(resolveActiveGlobalReceivingWallet(client), { status: 503, code: "GLOBAL_RECEIVING_WALLET_NOT_READY" });
});

test("resolver rejects an active record with the wrong network", async () => {
  const client = mockClient(async () => ({ data: { ...registry, network: "testnet" }, error: null }));
  await assert.rejects(resolveActiveGlobalReceivingWallet(client), { status: 503, code: "GLOBAL_RECEIVING_WALLET_NOT_READY" });
});

test("bind sends the exact server-resolved registry identity and payment details", async () => {
  const client = mockClient(async (name, args) => {
    assert.equal(name, "bind_global_receiving_wallet_payment_v1");
    assert.equal(args.p_registry_id, registry.registry_id);
    assert.equal(args.p_registry_version, 4);
    assert.equal(args.p_wallet_address, registry.wallet_address);
    assert.equal(args.p_project_type, "core");
    return { data: { success: true, payment_id: paymentInput.paymentId, wallet_address: registry.wallet_address, registry_version: 4 }, error: null };
  });
  const result = await bindGlobalReceivingWalletPayment(client, paymentInput, registry);
  assert.equal(result.payment_id, paymentInput.paymentId);
});

test("binding lookup returns the originally bound address even after current wallet rotation", async () => {
  const oldAddress = registry.wallet_address;
  const client = mockClient(async (name) => {
    assert.equal(name, "get_global_receiving_wallet_payment_binding_v1");
    return { data: {
      payment_id: paymentInput.paymentId,
      project_type: "core",
      project_id: paymentInput.projectId,
      payer_pi_uid: paymentInput.piUid,
      amount: paymentInput.amount,
      action: paymentInput.action,
      registry_id: registry.registry_id,
      registry_version: 4,
      wallet_address: oldAddress,
      state: "bound"
    }, error: null };
  });
  const result = await getGlobalReceivingWalletPaymentBinding(client, paymentInput);
  assert.equal(result.wallet_address, oldAddress);
  assert.equal(result.registry_version, 4);
});

test("final Pi DTO must prove recipient, sender, amount, Mainnet and U2A direction", () => {
  const binding = {
    payment_id: paymentInput.paymentId,
    payer_pi_uid: paymentInput.piUid,
    amount: paymentInput.amount,
    wallet_address: registry.wallet_address
  };
  const payment = {
    identifier: paymentInput.paymentId,
    user_uid: paymentInput.piUid,
    amount: paymentInput.amount,
    network: "Pi Network",
    direction: "user_to_app",
    to_address: registry.wallet_address
  };
  assert.equal(assertPaymentMatchesGlobalReceivingBinding(payment, binding), true);
  assert.throws(() => assertPaymentMatchesGlobalReceivingBinding({ ...payment, to_address: "GWRONG" }, binding), { code: "PI_PAYMENT_RECIPIENT_MISMATCH" });
  assert.throws(() => assertPaymentMatchesGlobalReceivingBinding({ ...payment, network: "testnet" }, binding), { code: "PI_PAYMENT_DIRECTION_OR_NETWORK_INVALID" });
  assert.throws(() => assertPaymentMatchesGlobalReceivingBinding({ ...payment, user_uid: "different-user" }, binding), { code: "PI_PAYMENT_SENDER_MISMATCH" });
  assert.throws(() => assertPaymentMatchesGlobalReceivingBinding({ ...payment, amount: 12 }, binding), { code: "PI_PAYMENT_AMOUNT_MISMATCH" });
});
