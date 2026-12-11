"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const { reserveCoreLiquidityCapacity } = require("../tooling/templates/core-liquidity-capacity");

const ids = {
  project: "11111111-1111-4111-8111-111111111111",
  registry: "22222222-2222-4222-8222-222222222222",
  binding: "33333333-3333-4333-8333-333333333333",
  reservation: "44444444-4444-4444-8444-444444444444"
};

function mockSupabase(data, error = null) {
  const calls = [];
  return {
    calls,
    schema(schemaName) {
      calls.push({ schemaName });
      return {
        async rpc(name, args) {
          calls.push({ name, args });
          return { data, error };
        }
      };
    }
  };
}

const input = {
  paymentId: "PI-PAYMENT-001",
  projectId: ids.project,
  payerPiUid: "pi-user-001",
  amount: 25,
  registryId: ids.registry,
  registryVersion: 4,
  walletAddress: "GABCDEFGHIJKLMNOPQRSTUVWXYZ234567ABCDEFGHIJKLMNOPQRSTUVWXYZ",
  metadata: { engine: "CORE_LIQUIDITY_V1", network: "mainnet", action: "add_liquidity" }
};

const validResponse = {
  success: true,
  network: "mainnet",
  project_id: ids.project,
  payment_id: input.paymentId,
  binding_id: ids.binding,
  binding_state: "bound",
  capacity_reservation_id: ids.reservation,
  reservation_state: "reserved",
  registry_id: ids.registry,
  registry_version: 4,
  wallet_address: input.walletAddress,
  idempotent: false
};

test("reserves capacity through the private Mainnet RPC and returns the binding contract", async () => {
  const client = mockSupabase(validResponse);
  const result = await reserveCoreLiquidityCapacity(client, input);
  assert.equal(client.calls[0].schemaName, "albukhr_security");
  assert.equal(client.calls[1].name, "reserve_core_liquidity_capacity_v1");
  assert.equal(client.calls[1].args.p_network, undefined);
  assert.equal(client.calls[1].args.p_project_id, ids.project);
  assert.equal(client.calls[1].args.p_amount, 25);
  assert.equal(result.state, "bound");
  assert.equal(result.capacityReservationId, ids.reservation);
  assert.equal(result.capacityReservationState, "reserved");
});

test("fails closed when the database RPC returns a mismatched project or reservation", async () => {
  const client = mockSupabase({ ...validResponse, project_id: "99999999-9999-4999-8999-999999999999" });
  await assert.rejects(() => reserveCoreLiquidityCapacity(client, input), /invalid binding\/reservation contract/i);
});

test("fails closed when the private reservation RPC errors", async () => {
  const client = mockSupabase(null, { code: "23514" });
  await assert.rejects(() => reserveCoreLiquidityCapacity(client, input), /could not be reserved/i);
});

test("rejects invalid project IDs, non-positive amounts and invalid registry versions before RPC", async () => {
  const client = mockSupabase(validResponse);
  await assert.rejects(() => reserveCoreLiquidityCapacity(client, { ...input, projectId: "not-a-uuid" }), /context is invalid/i);
  await assert.rejects(() => reserveCoreLiquidityCapacity(client, { ...input, amount: 0 }), /context is invalid/i);
  await assert.rejects(() => reserveCoreLiquidityCapacity(client, { ...input, registryVersion: 0 }), /context is invalid/i);
  assert.equal(client.calls.length, 0);
});
