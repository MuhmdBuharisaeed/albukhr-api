"use strict";

/*
 * Applies the reviewed WP2 API-source patch to an existing albukhr-api checkout.
 * It does not commit, push, deploy, execute SQL, or change environment variables.
 * All source anchors are validated before any file is written.
 */
const fs = require("node:fs");
const path = require("node:path");

function replaceExactly(source, before, after, label) {
  const first = source.indexOf(before);
  if (first < 0 || source.indexOf(before, first + before.length) >= 0) {
    throw new Error(`${label}: expected exactly one source anchor; found ${first < 0 ? 0 : "multiple"}. No files written.`);
  }
  return source.slice(0, first) + after + source.slice(first + before.length);
}

function apply(rootDir, write = true) {
  const root = path.resolve(rootDir);
  const corePath = path.join(root, "src/core-liquidity-gateway.js");
  const financialPath = path.join(root, "src/financial-gateway.js");
  const payoutPath = path.join(root, "src/a2u-payout-service.js");
  const runnerPath = path.join(root, "scripts/run-offline-tests.js");
  const helperPath = path.join(root, "src/core-liquidity-capacity.js");
  for (const file of [corePath, financialPath, payoutPath, runnerPath]) {
    if (!fs.existsSync(file)) throw new Error(`Required source file missing: ${file}`);
  }
  if (fs.existsSync(helperPath)) throw new Error(`Refusing to overwrite existing file: ${helperPath}`);

  let core = fs.readFileSync(corePath, "utf8");
  let financial = fs.readFileSync(financialPath, "utf8");
  let payout = fs.readFileSync(payoutPath, "utf8");
  let runner = fs.readFileSync(runnerPath, "utf8");

  core = replaceExactly(core,
    "  bindMainnetReceivingWalletPayment,\n",
    "",
    "Core Liquidity import");
  core = replaceExactly(core,
    'const ENGINE = "CORE_LIQUIDITY_V1";\n',
    'const ENGINE = "CORE_LIQUIDITY_V1";\nconst { reserveCoreLiquidityCapacity } = require("./core-liquidity-capacity");\n',
    "Core Liquidity helper import");
  core = replaceExactly(core,
    "  const bindPaymentFn = overrides.bindMainnetReceivingWalletPayment || bindMainnetReceivingWalletPayment;\n",
    "  const reserveCapacityFn = overrides.reserveCoreLiquidityCapacity || reserveCoreLiquidityCapacity;\n",
    "Core Liquidity reserve dependency");
  core = replaceExactly(core,
    `binding = await bindPaymentFn(db, {\n          ...context,\n          registryId: registry.registryId,\n          registryVersion: registry.registryVersion,\n          walletAddress: registry.walletAddress,\n          metadata: bindingMetadata(project, authorizedReadiness)\n        });`,
    `binding = await reserveCapacityFn(db, {\n          ...context,\n          registryId: registry.registryId,\n          registryVersion: registry.registryVersion,\n          walletAddress: registry.walletAddress,\n          metadata: bindingMetadata(project, authorizedReadiness)\n        });`,
    "Core Liquidity binding-to-reservation call");

  financial = replaceExactly(financial,
    "const WITHDRAWAL_FEE_RATE = 0.01;\n",
    "",
    "Withdrawal API hardcoded fee constant");
  financial = replaceExactly(financial,
    "    const feePreview = Number((requestedAmount * WITHDRAWAL_FEE_RATE).toFixed(3));\n",
    "",
    "Withdrawal API fee preview calculation");
  financial = replaceExactly(financial,
    `    return res.status(201).json({\n      success: true, data,\n      fee_preview: { fee_rate: WITHDRAWAL_FEE_RATE, fee_amount: feePreview, total_deduction: Number((requestedAmount + feePreview).toFixed(3)), wallet_receive: requestedAmount }\n    });`,
    `    const feeRate = Number(data?.fee_rate);\n    const feeAmount = Number(data?.fee_amount);\n    const totalDeduction = Number(data?.total_deduction);\n    const walletReceive = Number(data?.wallet_receive ?? data?.net_amount);\n    if (!data?.fee_policy_id || !Number.isFinite(feeRate) || feeRate < 0 || feeRate > 1 ||\n        !Number.isFinite(feeAmount) || feeAmount < 0 || !Number.isFinite(totalDeduction) ||\n        !Number.isFinite(walletReceive)) {\n      throw httpError(502, "The database withdrawal fee-policy snapshot is incomplete or invalid.");\n    }\n    return res.status(201).json({\n      success: true, data,\n      fee_preview: {\n        fee_policy_id: data.fee_policy_id,\n        fee_rate: feeRate,\n        fee_amount: feeAmount,\n        total_deduction: totalDeduction,\n        wallet_receive: walletReceive\n      }\n    });`,
    "Withdrawal API persisted fee snapshot response");

  payout = replaceExactly(payout,
    "const WITHDRAWAL_FEE_RATE = 0.01;\n",
    "",
    "A2U worker hardcoded fee constant");
  payout = replaceExactly(payout,
    '      .select("id,stake_id,user_id,pi_uid,project_id,project_code,network,withdrawal_type,requested_amount,fee_rate,fee_amount,net_amount,wallet_address,status,txid")',
    '      .select("id,stake_id,user_id,pi_uid,project_id,project_code,network,withdrawal_type,requested_amount,fee_policy_id,fee_rate,fee_amount,net_amount,wallet_address,status,txid")',
    "A2U worker fee snapshot column selection");
  payout = replaceExactly(payout,
    `    const walletReceive = Number(request.net_amount ?? request.requested_amount);\n    const feeRate = Number(request.fee_rate ?? WITHDRAWAL_FEE_RATE);\n    const feeAmount = Number(request.fee_amount ?? requestedAmount * feeRate);\n    const totalDeduction = Number((requestedAmount + feeAmount).toFixed(3));`,
    `    const walletReceive = Number(request.net_amount);\n    const feeRate = Number(request.fee_rate);\n    const feeAmount = Number(request.fee_amount);\n    const totalDeduction = requestedAmount + feeAmount;`,
    "A2U worker fee snapshot normalization");
  payout = replaceExactly(payout,
    `    if (!closeEnough(feeRate, WITHDRAWAL_FEE_RATE)) {\n      throw httpError(409, "Withdrawal fee policy differs from the currently reviewed payout contract.", "WITHDRAWAL_FEE_POLICY_MISMATCH");\n    }\n    if (!Number.isFinite(feeAmount) || feeAmount < 0 || !closeEnough(totalDeduction, requestedAmount + feeAmount)) {\n      throw httpError(409, "Withdrawal fee amount is invalid.", "WITHDRAWAL_FEE_AMOUNT_INVALID");\n    }`,
    `    if (!request.fee_policy_id || !Number.isFinite(feeRate) || feeRate < 0 || feeRate > 1 ||\n        !Number.isFinite(feeAmount) || feeAmount < 0 || !Number.isFinite(totalDeduction)) {\n      throw httpError(409, "Persisted withdrawal fee-policy snapshot is missing or invalid.", "WITHDRAWAL_FEE_SNAPSHOT_INVALID");\n    }`,
    "A2U worker fee snapshot validation");

  runner = replaceExactly(runner,
    '  "tests/withdrawal-history-contract.test.js"\n',
    '  "tests/withdrawal-history-contract.test.js",\n  "tests/apply-source-patches.test.cjs",\n  "tests/core-liquidity-capacity.test.cjs",\n  "tests/wp2-migration-static.test.cjs"\n',
    "Offline test runner registration");

  const helper = fs.readFileSync(path.join(__dirname, "templates/core-liquidity-capacity.js"), "utf8");

  if (write) {
    fs.mkdirSync(path.dirname(helperPath), { recursive: true });
    const pending = [
      [corePath, core],
      [financialPath, financial],
      [payoutPath, payout],
      [runnerPath, runner],
      [helperPath, helper]
    ];
    const temp = [];
    try {
      for (const [file, content] of pending) {
        const tempPath = `${file}.wp2.tmp`;
        fs.writeFileSync(tempPath, content, "utf8");
        temp.push([tempPath, file]);
      }
      for (const [tempPath, file] of temp) fs.renameSync(tempPath, file);
    } catch (error) {
      for (const [tempPath] of temp) { try { fs.rmSync(tempPath, { force: true }); } catch {} }
      throw error;
    }
  }
  return { root, write, changed: [corePath, financialPath, payoutPath, runnerPath, helperPath] };
}

if (require.main === module) {
  const args = process.argv.slice(2);
  const checkOnly = args.includes("--check");
  const root = args.find((arg) => !arg.startsWith("--")) || process.cwd();
  try {
    const result = apply(root, !checkOnly);
    process.stdout.write(`${checkOnly ? "Patch preflight passed" : "Source patches applied"}:\n${result.changed.map((item) => ` - ${item}`).join("\n")}\n`);
  } catch (error) {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  }
}

module.exports = { apply, replaceExactly };
