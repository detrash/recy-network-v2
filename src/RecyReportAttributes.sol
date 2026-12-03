// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Ownable} from "lib/openzeppelin-contracts/contracts/access/Ownable.sol";
import {Ownable2Step} from "lib/openzeppelin-contracts/contracts/access/Ownable2Step.sol";

/**
 * @title RecyReportAttributes (V2 — JSON/SVG Sanitized Attribute Registry)
 */
contract RecyReportAttributes is Ownable2Step {
    string private constant DEFAULT_MATERIAL_SVG =
        "M264.4 95.01c-35.6-.06-80.2 11.19-124.2 34.09C96.27 152 61.45 182 41.01 211.3c-20.45 ";

    // Preserved original indices (0..10) for frontend/API compatibility
    string[] public material = [
        "Undefined",
        "Plastic",
        "Glass",
        "Metal",
        "Paper",
        "Glass",
        "E-Waste",
        "Organic",
        "Textile",
        "Hazardous",
        "Chemical"
    ];

    mapping(uint256 => string) private _customMaterialSvg;

    string[] public recycleType = [
        "Undefined",
        "Composting",
        "Incineration",
        "Mechanical Recycling",
        "Pyrolysis",
        "Refuse-Derived Fuel",
        "Thermal Recycling"
    ];

    string[] public recycleShape = ["Undefined", "Pellets", "Bricks"];

    string[] public disposalMethod = [
        "Undefined",
        "Landfill",
        "Incineration",
        "Recycling",
        "Composting",
        "Anaerobic Digestion",
        "Waste-to-Energy",
        "Plasma Gasification"
    ];

    event MaterialAdded(uint256 indexed index, string name);
    event MaterialUpdated(uint256 indexed index, string name);
    event RecycleTypeAdded(uint256 indexed index, string name);
    event DisposalMethodAdded(uint256 indexed index, string name);
    event RecycleShapeAdded(uint256 indexed index, string name);

    error EmptyValue();
    error UnsafeCharacter();
    error InvalidIndex();

    constructor(address _initialOwner) Ownable(_initialOwner) {}

    function materialCount() external view returns (uint256) {
        return material.length;
    }

    function recycleTypeCount() external view returns (uint256) {
        return recycleType.length;
    }

    function recycleShapeCount() external view returns (uint256) {
        return recycleShape.length;
    }

    function disposalMethodCount() external view returns (uint256) {
        return disposalMethod.length;
    }

    function getMaterial(uint256 index) public view returns (string memory) {
        if (index >= material.length) revert InvalidIndex();
        return material[index];
    }

    function materialSvg(uint256 index) public view returns (string memory) {
        return getMaterialSvg(index);
    }

    function getMaterialSvg(uint256 index) public view returns (string memory) {
        if (index >= material.length) revert InvalidIndex();
        string memory custom = _customMaterialSvg[index];
        return bytes(custom).length > 0 ? custom : DEFAULT_MATERIAL_SVG;
    }

    function getRecycleType(uint256 index) public view returns (string memory) {
        if (index >= recycleType.length) revert InvalidIndex();
        return recycleType[index];
    }

    function getDisposalMethod(uint256 index) public view returns (string memory) {
        if (index >= disposalMethod.length) revert InvalidIndex();
        return disposalMethod[index];
    }

    function getRecycleShape(uint256 index) public view returns (string memory) {
        if (index >= recycleShape.length) revert InvalidIndex();
        return recycleShape[index];
    }

    function getMaterials() public view returns (string[] memory) {
        return material;
    }

    function getMaterialSvgs() public view returns (string[] memory svgs) {
        uint256 len = material.length;
        svgs = new string[](len);
        for (uint256 i = 0; i < len; i++) {
            string memory custom = _customMaterialSvg[i];
            svgs[i] = bytes(custom).length > 0 ? custom : DEFAULT_MATERIAL_SVG;
        }
    }

    function getRecycleTypes() public view returns (string[] memory) {
        return recycleType;
    }

    function getDisposalMethods() public view returns (string[] memory) {
        return disposalMethod;
    }

    function getRecycleShapes() public view returns (string[] memory) {
        return recycleShape;
    }

    function addMaterial(string calldata newMaterial, string calldata newMaterialSvg) external onlyOwner {
        _validateJsonSafeString(newMaterial);
        _validateSvgPath(newMaterialSvg);

        uint256 idx = material.length;
        material.push(newMaterial);
        _customMaterialSvg[idx] = newMaterialSvg;
        emit MaterialAdded(idx, newMaterial);
    }

    function updateMaterial(uint256 index, string calldata newMaterial, string calldata newMaterialSvg)
        external
        onlyOwner
    {
        if (index == 0 || index >= material.length) revert InvalidIndex();
        _validateJsonSafeString(newMaterial);
        _validateSvgPath(newMaterialSvg);

        material[index] = newMaterial;
        _customMaterialSvg[index] = newMaterialSvg;
        emit MaterialUpdated(index, newMaterial);
    }

    function addRecycleType(string calldata newRecycleType) external onlyOwner {
        _validateJsonSafeString(newRecycleType);
        uint256 idx = recycleType.length;
        recycleType.push(newRecycleType);
        emit RecycleTypeAdded(idx, newRecycleType);
    }

    function addDisposalMethod(string calldata newDisposalMethod) external onlyOwner {
        _validateJsonSafeString(newDisposalMethod);
        uint256 idx = disposalMethod.length;
        disposalMethod.push(newDisposalMethod);
        emit DisposalMethodAdded(idx, newDisposalMethod);
    }

    function addRecycleShape(string calldata newRecycleShape) external onlyOwner {
        _validateJsonSafeString(newRecycleShape);
        uint256 idx = recycleShape.length;
        recycleShape.push(newRecycleShape);
        emit RecycleShapeAdded(idx, newRecycleShape);
    }

    function _validateJsonSafeString(string calldata value) internal pure {
        bytes calldata b = bytes(value);
        uint256 len = b.length;
        if (len == 0) revert EmptyValue();
        for (uint256 i = 0; i < len; i++) {
            bytes1 c = b[i];
            if (c < 0x20 || c == 0x7f || c == 0x22 || c == 0x5c) {
                revert UnsafeCharacter();
            }
        }
    }

    function _validateSvgPath(string calldata value) internal pure {
        bytes calldata b = bytes(value);
        uint256 len = b.length;
        if (len == 0) revert EmptyValue();
        for (uint256 i = 0; i < len; i++) {
            bytes1 c = b[i];
            if (c < 0x20 || c == 0x7f || c == 0x22 || c == 0x3c || c == 0x3e || c == 0x5c) {
                revert UnsafeCharacter();
            }
        }
    }
}
