const WITHDRAWAL_FEE_RATE = 0.01;
function closeEnough(a, b) { return Math.abs(Number(a)-Number(b)) < 1e-9; }
function httpError(status, message, code) { const error = new Error(message); error.status=status;error.code=code;return error; }
async function worker(supabase, request, requestedAmount) {
  const { data: row, error } = await supabase
      .from("withdrawal_requests")
      .select("id,stake_id,user_id,pi_uid,project_id,project_code,network,withdrawal_type,requested_amount,fee_rate,fee_amount,net_amount,wallet_address,status,txid");
    const walletReceive = Number(request.net_amount ?? request.requested_amount);
    const feeRate = Number(request.fee_rate ?? WITHDRAWAL_FEE_RATE);
    const feeAmount = Number(request.fee_amount ?? requestedAmount * feeRate);
    const totalDeduction = Number((requestedAmount + feeAmount).toFixed(3));
    if (!closeEnough(walletReceive, requestedAmount)) {
      throw httpError(409, "Withdrawal net amount contract is invalid.", "WITHDRAWAL_NET_AMOUNT_INVALID");
    }
    if (!closeEnough(feeRate, WITHDRAWAL_FEE_RATE)) {
      throw httpError(409, "Withdrawal fee policy differs from the currently reviewed payout contract.", "WITHDRAWAL_FEE_POLICY_MISMATCH");
    }
    if (!Number.isFinite(feeAmount) || feeAmount < 0 || !closeEnough(totalDeduction, requestedAmount + feeAmount)) {
      throw httpError(409, "Withdrawal fee amount is invalid.", "WITHDRAWAL_FEE_AMOUNT_INVALID");
    }
    return {row,error};
}
