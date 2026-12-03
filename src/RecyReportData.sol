// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Strings} from "lib/openzeppelin-contracts/contracts/utils/Strings.sol";
import {Base64} from "lib/openzeppelin-contracts/contracts/utils/Base64.sol";
import {ERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {RecyReportAttributes} from "./RecyReportAttributes.sol";
import {RecyReportSvg} from "./RecyReportSvg.sol";
import {RecyConstants} from "./lib/RecyConstants.sol";
import {RecyTypes} from "./lib/RecyTypes.sol";
import {RecyErrors} from "./lib/RecyErrors.sol";

/**
 * @title RecyReportData (V2 — JSON-Escaped Metadata & Exact Sub-1 cRECY Decimal Formatting)
 */
contract RecyReportData {
    RecyReportAttributes public immutable attributes;
    RecyReportSvg public immutable svg;

    constructor(address _attributesAddress, address _svgAddress) {
        if (
            _attributesAddress == address(0) || _attributesAddress.code.length == 0 || _svgAddress == address(0)
                || _svgAddress.code.length == 0
        ) {
            revert RecyErrors.AddressInvalid();
        }
        attributes = RecyReportAttributes(_attributesAddress);
        svg = RecyReportSvg(_svgAddress);
    }

    function tokenUriAttributes(
        uint256 _tokenId,
        uint8 _status,
        ERC20 _token,
        RecyTypes.RecyReward memory _reward,
        RecyTypes.RecyInfo memory _info,
        RecyTypes.RecyMaterials[] memory _materials
    ) external view returns (string memory) {
        string memory image = string.concat("data:image/svg+xml;base64,", Base64.encode(bytes(generateSvg(_status))));

        return string.concat(
            "data:application/json;base64,",
            Base64.encode(
                bytes(
                    string.concat(
                        '{"name":"RecyReport #',
                        Strings.toString(_tokenId),
                        '", "description":"This is a Recycle Report NFT that was obtained by recycling materials.","image":"',
                        image,
                        '","attributes": [',
                        generateStatusText(_status),
                        generateWasteAmountText(_info.wasteAmount),
                        generateRecycleDateText(_info.recycleDate),
                        generateValidationDateText(_info.validationDate),
                        generateRewardText(_status, _reward, _token),
                        generateMaterialsText(_materials),
                        "]}"
                    )
                )
            )
        );
    }

    function tokenJson(
        uint256 _tokenId,
        uint8 _status,
        ERC20 _token,
        RecyTypes.RecyReward memory _reward,
        RecyTypes.RecyInfo memory _info,
        RecyTypes.RecyMaterials[] memory _materials
    ) external view returns (string memory) {
        return string.concat(
            '{"name":"RecyReport #',
            Strings.toString(_tokenId),
            '", "description":"This is a Recycle Report NFT that was obtained by recycling materials.","attributes": [',
            generateStatusText(_status),
            generateWasteAmountText(_info.wasteAmount),
            generateRecycleDateText(_info.recycleDate),
            generateValidationDateText(_info.validationDate),
            generateRewardText(_status, _reward, _token),
            generateMaterialsText(_materials),
            "]}"
        );
    }

    function generateSvg(uint8 _status) internal view returns (string memory) {
        if (_status == RecyConstants.RECYCLE_CREATED) {
            return svg.getTrashcan();
        } else if (_status == RecyConstants.RECYCLE_COMPLETED) {
            return svg.getRecycle();
        } else if (_status == RecyConstants.RECYCLE_INVALIDATED) {
            return svg.getInvalidated();
        } else if (_status == RecyConstants.RECYCLE_VALIDATED || _status == RecyConstants.RECYCLE_REWARDED) {
            return svg.getCoins(_status);
        } else {
            revert RecyErrors.RecyReportInvalidStatus();
        }
    }

    function generateMaterialsText(RecyTypes.RecyMaterials[] memory _materials)
        internal
        view
        returns (string memory materials)
    {
        uint256 count = attributes.materialCount();
        for (uint256 i = 0; i < _materials.length; i++) {
            uint256 matIdx = _materials[i].material;
            string memory matName = matIdx < count ? _escapeJsonString(attributes.getMaterial(matIdx)) : "Unknown";
            materials = string.concat(
                materials,
                ',{"trait_type":"',
                matName,
                '","value":',
                Strings.toString(_materials[i].amountRecycled),
                ',"max_value":',
                Strings.toString(_materials[i].amountRecycled),
                "}"
            );
        }
    }

    function generateValidationDateText(uint256 _validationDate) internal pure returns (string memory validationDate) {
        if (_validationDate > 0) {
            validationDate = string.concat(
                ',{"display_type":"date","trait_type":"Validation Date","value":',
                Strings.toString(_validationDate),
                "}"
            );
        }
    }

    function generateRecycleDateText(uint256 _recycleDate) internal pure returns (string memory recycleDate) {
        if (_recycleDate > 0) {
            recycleDate = string.concat(
                ',{"display_type":"date","trait_type":"Recycle Date","value":', Strings.toString(_recycleDate), "}"
            );
        }
    }

    function generateWasteAmountText(uint256 _wasteAmount) internal pure returns (string memory wasteAmount) {
        if (_wasteAmount > 0) {
            wasteAmount =
                string.concat(',{"trait_type":"Waste Amount (mg)","value":', Strings.toString(_wasteAmount), "}");
        }
    }

    function generateRewardText(uint8 _status, RecyTypes.RecyReward memory _reward, ERC20 _token)
        internal
        view
        returns (string memory reward)
    {
        if (_status == RecyConstants.RECYCLE_VALIDATED || _status == RecyConstants.RECYCLE_REWARDED) {
            uint256 rewardPaid = _status == RecyConstants.RECYCLE_REWARDED ? _reward.rewardAmount : 0;
            reward = string.concat(
                ',{"trait_type":"Reward Claimed","value":',
                _formatTokenAmount(rewardPaid),
                ',"max_value":',
                _formatTokenAmount(_reward.rewardAmount),
                '},{"trait_type":"Reward Token","value":"',
                _escapeJsonString(_token.symbol()),
                '"},{"display_type":"date","trait_type":"Reward Unlock Date","value":',
                Strings.toString(_reward.rewardUnlockDate),
                "}"
            );
        }
    }

    function generateStatusText(uint8 _status) internal pure returns (string memory status) {
        status = string.concat('{"trait_type":"Status","value":"', getStatus(_status), '"}');
    }

    function getStatus(uint8 _status) internal pure returns (string memory) {
        if (_status == RecyConstants.RECYCLE_CREATED) {
            return "Created";
        } else if (_status == RecyConstants.RECYCLE_COMPLETED) {
            return "Completed";
        } else if (_status == RecyConstants.RECYCLE_VALIDATED) {
            return "Validated";
        } else if (_status == RecyConstants.RECYCLE_REWARDED) {
            return "Rewarded";
        } else if (_status == RecyConstants.RECYCLE_INVALIDATED) {
            return "Invalidated";
        } else {
            revert RecyErrors.RecyReportInvalidStatus();
        }
    }

    function _formatTokenAmount(uint256 amountWei) internal pure returns (string memory) {
        uint256 whole = amountWei / RecyConstants.ONE_E18;
        uint256 frac = amountWei % RecyConstants.ONE_E18;
        if (frac == 0) {
            return Strings.toString(whole);
        }

        bytes memory digits = new bytes(18);
        uint256 temp = frac;
        for (uint256 i = 18; i > 0; i--) {
            digits[i - 1] = bytes1(uint8(48 + (temp % 10)));
            temp /= 10;
        }

        uint256 trimmedLen = 18;
        while (trimmedLen > 0 && digits[trimmedLen - 1] == 0x30) {
            trimmedLen--;
        }

        bytes memory trimmed = new bytes(trimmedLen);
        for (uint256 i = 0; i < trimmedLen; i++) {
            trimmed[i] = digits[i];
        }

        return string.concat(Strings.toString(whole), ".", string(trimmed));
    }

    function _escapeJsonString(string memory input) internal pure returns (string memory) {
        bytes memory src = bytes(input);
        uint256 len = src.length;
        uint256 outLen = 0;

        for (uint256 i = 0; i < len; i++) {
            bytes1 c = src[i];
            if (c < 0x20 || c == 0x7f) continue;
            if (c == 0x22 || c == 0x5c) {
                outLen += 2;
            } else {
                outLen += 1;
            }
        }

        bytes memory out = new bytes(outLen);
        uint256 j = 0;
        for (uint256 i = 0; i < len; i++) {
            bytes1 c = src[i];
            if (c < 0x20 || c == 0x7f) continue;
            if (c == 0x22 || c == 0x5c) {
                out[j++] = 0x5c;
                out[j++] = c;
            } else {
                out[j++] = c;
            }
        }
        return string(out);
    }
}
