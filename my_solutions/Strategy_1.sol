// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AMMStrategyBase} from "./AMMStrategyBase.sol";
import {IAMMStrategy, TradeInfo} from "./IAMMStrategy.sol";

/// @title Starter Strategy - 50 Basis Points
/// @notice A starting point with fixed 50 bps fees. 
/// @notice This strategy gets an Average Edge score: 281.69
contract Strategy is AMMStrategyBase {

    uint256 public constant FEE = 50 * BPS;

    function afterInitialize(
        uint256,
        uint256
    ) external pure override returns (uint256, uint256) {
        return (FEE, FEE);
    }

    function afterSwap(
        TradeInfo calldata trade
    ) external override returns (uint256, uint256) {
        
        // slots[0] = current fee (WAD, e.g. 30e14 = 30bps)
        // slots[1] = last timestamp
        // slots[2] = last side (0 = sell, 1 = buy)
        // slots[3] = EMA of trade size as fraction of reserves

        uint256 fee = slots[0];
        if (fee == 0) {
            // Start slightly above the 30bps normalizer
            fee = bpsToWad(35);
        }

        // Trade size relative to Y reserves (0–1 in WAD)
        uint256 tradeRatio = wdiv(trade.amountY, trade.reserveY);

        // Update an exponential moving average of trade intensity
        uint256 intensity = slots[3];
        uint256 alpha = 9e17; // 0.9 in WAD, slow decay
        uint256 oneMinusAlpha = WAD - alpha;

        if (intensity == 0) {
            intensity = tradeRatio;
        } else {
            intensity = wmul(intensity, alpha) + wmul(tradeRatio, oneMinusAlpha);
        }

        // Market regime thresholds
        uint256 highIntensity = WAD / 40;  // ~2.5% of reserves
        uint256 lowIntensity  = WAD / 200; // 0.5% of reserves

        // Directional flow: widen faster if flow keeps hitting from same side
        uint256 lastSide = slots[2];
        bool sameDirection = (slots[1] != 0 && ((trade.isBuy ? 1 : 0) == lastSide));

        uint256 baseFee = bpsToWad(30); // neutral target around normalizer

        if (sameDirection && intensity > highIntensity) {
            // Strong, one-sided flow: protect against informed order flow
            fee = fee + bpsToWad(5); // widen by 5bps
        } else {
            // Choose a regime-dependent target fee
            uint256 target = baseFee;
            if (intensity < lowIntensity) {
                // Quiet market: compete more aggressively for flow
                target = bpsToWad(20);
            } else if (intensity > highIntensity) {
                // Choppy/high-volume but not clearly one-sided
                target = bpsToWad(40);
            }

            // Slowly move current fee toward target (±1bps per trade)
            uint256 step = bpsToWad(1);
            if (fee > target + step) {
                fee = fee - step;
            } else if (fee + step < target) {
                fee = fee + step;
            } else {
                fee = target;
            }
        }

        // Keep fee in a reasonable band [5bps, 80bps] and within global clamp
        uint256 minFee = bpsToWad(5);
        uint256 maxFee = bpsToWad(80);
        if (fee < minFee) fee = minFee;
        if (fee > maxFee) fee = maxFee;
        fee = clampFee(fee);

        // Persist state for next trade
        slots[0] = fee;
        slots[1] = trade.timestamp;
        slots[2] = trade.isBuy ? 1 : 0;
        slots[3] = intensity;

        return (fee, fee);
    }

    function getName() external pure override returns (string memory) {
        return "StarterStrategy";
    }


}
