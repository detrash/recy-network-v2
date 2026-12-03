// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";
import {SafeCast} from "lib/openzeppelin-contracts/contracts/utils/math/SafeCast.sol";

library RecyReward {
    uint256 private constant ONE_E18 = 1e18;

    // Exact cumulative supply caps (sum of all 6 epochs = 22,000,000 cRECY hard cap)
    uint256 public constant FIRST_EPOCH = 2_138_428 * ONE_E18; // +2,138,428 @ 1 cRECY/kg
    uint256 public constant SECOND_EPOCH = 3_528_409 * ONE_E18; // +1,389,981 @ 0.5 cRECY/kg
    uint256 public constant THIRD_EPOCH = 9_882_748 * ONE_E18; // +6,354,339 @ 0.1 cRECY/kg
    uint256 public constant FOURTH_EPOCH = 12_775_428 * ONE_E18; // +2,892,680 @ 0.01 cRECY/kg
    uint256 public constant FIFTH_EPOCH = 15_895_114 * ONE_E18; // +3,119,686 @ 0.0001 cRECY/kg
    uint256 public constant SIXTH_EPOCH = 22_000_000 * ONE_E18; // +6,104,886 @ 0.000002815328847 cRECY/kg
    uint256 public constant LAST_EPOCH = SIXTH_EPOCH;

    // Milligrams of waste required to mint 1 whole cRECY (1e18 wei)
    uint256 public constant FIRST_EPOCH_REWARD = 1_000_000; // 1 kg
    uint256 public constant SECOND_EPOCH_REWARD = 2_000_000; // 2 kg
    uint256 public constant THIRD_EPOCH_REWARD = 10_000_000; // 10 kg
    uint256 public constant FOURTH_EPOCH_REWARD = 100_000_000; // 100 kg
    uint256 public constant FIFTH_EPOCH_REWARD = 10_000_000_000; // 10,000 kg
    uint256 public constant SIXTH_EPOCH_REWARD = 355_198_292_755; // 355,198.292755 kg
    uint256 public constant LAST_EPOCH_REWARD = SIXTH_EPOCH_REWARD;

    /**
     * @notice Computes piecewise cRECY reward (in wei) for `amountMg` (milligrams) given `effectiveSupply`.
     * @dev Splits mass cleanly across every crossed epoch boundary and hard-caps output at `SIXTH_EPOCH - effectiveSupply`.
     */
    function calculateReward(uint128 amountMg, uint256 effectiveSupply) internal pure returns (uint128) {
        if (amountMg == 0 || effectiveSupply >= SIXTH_EPOCH) {
            return 0;
        }

        uint256[6] memory caps = [FIRST_EPOCH, SECOND_EPOCH, THIRD_EPOCH, FOURTH_EPOCH, FIFTH_EPOCH, SIXTH_EPOCH];
        uint256[6] memory divisors = [
            FIRST_EPOCH_REWARD,
            SECOND_EPOCH_REWARD,
            THIRD_EPOCH_REWARD,
            FOURTH_EPOCH_REWARD,
            FIFTH_EPOCH_REWARD,
            SIXTH_EPOCH_REWARD
        ];

        uint256 remainingMg = uint256(amountMg);
        uint256 curSupply = effectiveSupply;
        uint256 accrued = 0;

        for (uint256 i = 0; i < 6 && remainingMg > 0 && curSupply < SIXTH_EPOCH; i++) {
            if (curSupply >= caps[i]) continue;

            uint256 roomTokens = caps[i] - curSupply;
            uint256 fullTierReward = Math.mulDiv(remainingMg, ONE_E18, divisors[i]);

            if (fullTierReward <= roomTokens) {
                accrued += fullTierReward;
                curSupply += fullTierReward;
                remainingMg = 0;
            } else {
                accrued += roomTokens;
                curSupply = caps[i];
                uint256 mgConsumed = Math.mulDiv(roomTokens, divisors[i], ONE_E18, Math.Rounding.Ceil);
                remainingMg = remainingMg > mgConsumed ? remainingMg - mgConsumed : 0;
            }
        }

        return SafeCast.toUint128(accrued);
    }
}
