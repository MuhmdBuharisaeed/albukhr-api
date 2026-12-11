const WITHDRAWAL_FEE_RATE = 0.01;
function httpError(status, message) { const error = new Error(message); error.status = status; return error; }
async function handler(requestedAmount, data, res) {
    const feePreview = Number((requestedAmount * WITHDRAWAL_FEE_RATE).toFixed(3));
    return res.status(201).json({
      success: true, data,
      fee_preview: { fee_rate: WITHDRAWAL_FEE_RATE, fee_amount: feePreview, total_deduction: Number((requestedAmount + feePreview).toFixed(3)), wallet_receive: requestedAmount }
    });
}
