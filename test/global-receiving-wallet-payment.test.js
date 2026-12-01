"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const {
  resolveMainnetReceivingWallet,
  bindMainnetReceivingWalletPayment,
  getMainnetReceivingWalletPaymentBinding
} = require("../src/global-receiving-wallet-payment");

function clientStub(handler) {
  const client = {
    calls: [],
    schema(name) {
      assert.equal(name, "albukhr_security");
      return {
        rpc: async (fn, args) => {
          client.calls.push({ fn, args });
          return handler(fn, args);
        }
      };
    }
  };
  return client;
}

const registry = {
  success: true,
  network: "mainnet",
  asset_code: "PI",
  purpose_code: "pi_u2a_receiving",
  registry_id: "c32b6a8d-4f3c-4a4b-9d25-1d73937f4f11",
  wallet_address: "GDGFTZOSBYPEXBJFMLHG56RSWR23P4L2CJYZUTBFJQOHDI5XJIPBSYTY",
  version_number: 3,
  status: "active"
};

const input = {
  paymentId: "pi-payment-123",
  projectType: "core",
  projectId: "8a0b8a84-2b0c-48d8-8d02-86b42ce0fb5c",
  payerPiUid: "pioneer-123",
  amount: 12.5,
  action: "core_investment"
};

const binding = {
  success: true,
  network: "mainnet",
  payment_id: input.paymentId,
  project_type: input.projectType,
  project_id: input.projectId,
  payer_pi_uid: input.payerPiUid,
  amount: input.amount,
  action: input.action,
  registry_id: registry.registry_id,
  registry_version: registry.version_number,
  wallet_address: registry.wallet_address,
  state: "bound",
  transaction_id: null
};

test("resolver validates the active Mainnet PI U2A registry record", async () => {
  const client = clientStub(async (fn) => {
    assert.equal(fn, "resolve_global_receiving_wallet_service_v1");
    return { data: registry, error: null };
  });

  const result = await resolveMainnetReceivingWallet(client);
  assert.equal(result.registryId, registry.registry_id);
  assert.equal(result.registryVersion, 3);
  assert.equal(result.walletAddress, registry.wallet_address);
});

test("resolver fails closed when no active Mainnet receiver exists", async () => {
  const client = clientStub(async () => ({
    data: null,
    error: {
      code: "P0002",
      message: "No active Mainnet PI U2A receiving wallet is registered."
    }
  }));

  await assert.rejects(resolveMainnetReceivingWallet(client), (error) => error.status === 409);
});

test("binder sends immutable registry identity and validates its result", async () => {
  const client = clientStub(async (fn, args) => {
    assert.equal(fn, "bind_global_receiving_wallet_payment_v1");
    assert.equal(args.p_registry_version, 3);
    assert.equal(args.p_wallet_address, registry.wallet_address);
    return { data: binding, error: null };
  });

  const result = await bindMainnetReceivingWalletPayment(client, {
    ...input,
    registryId: registry.registry_id,
    registryVersion: registry.version_number,
    walletAddress: registry.wallet_address,
    metadata: { source: "unit-test" }
  });

  assert.equal(result.state, "bound");
  assert.equal(result.registryVersion, 3);
});

test("binder rejects a response with a different wallet address", async () => {
  const client = clientStub(async () => ({
    data: { ...binding, wallet_address: "GDIFFERENTADDRESS" },
    error: null
  }));

  await assert.rejects(
    bindMainnetReceivingWalletPayment(client, {
      ...input,
      registryId: registry.registry_id,
      registryVersion: registry.version_number,
      walletAddress: registry.wallet_address
    }),
    (error) => error.status === 502
  );
});

test("lookup returns null only for the exact not-found RPC condition", async () => {
  const client = clientStub(async () => ({
    data: null,
    error: {
      code: "P0002",
      message: "A matching Mainnet payment-to-wallet binding was not found."
    }
  }));

  assert.equal(await getMainnetReceivingWalletPaymentBinding(client, input), null);
});

test("lookup returns and validates the immutable payment binding", async () => {
  const client = clientStub(async (fn) => {
    assert.equal(fn, "get_global_receiving_wallet_payment_binding_v1");
    return { data: binding, error: null };
  });

  const result = await getMainnetReceivingWalletPaymentBinding(client, input);
  assert.equal(result.walletAddress, registry.wallet_address);
  assert.equal(result.registryVersion, 3);
  assert.equal(result.state, "bound");
});

test("lookup does not hide unrelated RPC permission failures", async () => {
  const client = clientStub(async () => ({
    data: null,
    error: { code: "42501", message: "permission denied" }
  }));

  await assert.rejects(
    getMainnetReceivingWalletPaymentBinding(client, input),
    (error) => error.status === 403
  );
});
