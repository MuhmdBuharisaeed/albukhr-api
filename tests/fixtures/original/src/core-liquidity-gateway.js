const {
  resolveMainnetReceivingWallet,
  bindMainnetReceivingWalletPayment,
  getMainnetReceivingWalletPaymentBinding
} = require("./global-receiving-wallet-payment");
const ACTION = "add_liquidity";
const ENGINE = "CORE_LIQUIDITY_V1";
async function create(overrides, db, context, registry, project, authorizedReadiness) {
  const bindPaymentFn = overrides.bindMainnetReceivingWalletPayment || bindMainnetReceivingWalletPayment;
  let binding;
  binding = await bindPaymentFn(db, {
          ...context,
          registryId: registry.registryId,
          registryVersion: registry.registryVersion,
          walletAddress: registry.walletAddress,
          metadata: bindingMetadata(project, authorizedReadiness)
        });
  return binding;
}
function bindingMetadata() { return {}; }
