// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

/**
 * @title SolverPool
 * @notice Competitive solver liquidity pool for cross-chain DeFi yield aggregation
 * @dev Solvers compete on fees (0.1-5%), Platform takes 0.1-0.5% based on APY
 * @dev v2.1.0 - Fixed critical accounting and security bugs
 */
contract SolverPool is AccessControl, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    // ============================================
    // ROLES
    // ============================================
    bytes32 public constant PLATFORM_ROLE = keccak256("PLATFORM_ROLE");
    bytes32 public constant PROTOCOL_MANAGER_ROLE =
        keccak256("PROTOCOL_MANAGER_ROLE");

    // ============================================
    // CONSTANTS
    // ============================================
    IERC20 public immutable USDC;

    uint16 public constant MAX_SOLVER_FEE = 200; // 2% max
    uint16 public constant MIN_SOLVER_FEE = 10; // 0.1% min
    uint16 public constant MAX_PLATFORM_FEE = 50; // 0.5% max
    uint16 public constant MIN_PLATFORM_FEE = 15; // 0.15% min
    uint16 public constant FEE_DENOMINATOR = 10000; // Basis points
    uint256 public constant MAX_PREFERRED_PROTOCOLS = 50; // Prevent unbounded loops
    uint256 public constant FEE_RATE_CHANGE_DELAY = 7 days; // Cooldown for fee changes

    // ============================================
    // STATE VARIABLES
    // ============================================

    uint256 public minDeposit = 1000 * 10 ** 6; // 1000 USDC (6 decimals)
    address public platformTreasury; // Custodian for deployed funds

    struct Solver {
        uint256 totalDeposited; // Lifetime total deposited
        uint256 idleBalance; // Available for deployment
        uint256 deployedBalance; // Currently in protocols
        uint256 earnedFees; // Unclaimed fees
        uint16 feeRate; // Current fee in basis points (10-500)
        uint16 pendingFeeRate; // Pending fee rate (if changing)
        uint256 feeRateChangeTime; // When fee rate can be changed
        bool isActive;
        uint256 joinedAt;
    }

    struct Protocol {
        bytes32 nameHash; // Hash of name for cheaper storage
        bytes32 chainHash; // Hash of chain for cheaper storage
        address protocolAddress; // Contract address (must be our adapter)
        bool isWhitelisted;
        uint256 totalDeployed; // Total funds in this protocol
        uint256 totalYieldEarned; // Lifetime yield
        uint256 baseAPY; // Current APY in basis points (800 = 8%)
        uint16 platformFee; // Platform fee for this protocol
        uint256 addedAt;
    }

    struct Deployment {
        address solver; // Which solver's funds
        address protocol; // Which protocol
        uint256 amount; // Amount deployed
        uint256 timestamp; // When deployed
        uint16 lockedFeeRate; // Fee rate locked at deployment time
        bool isActive; // Still active?
    }

    struct DeploymentRequest {
        address solver;
        address protocol;
        uint256 amount;
    }

    // Mappings
    mapping(address => Solver) public solvers;
    mapping(address => Protocol) public protocols;
    mapping(uint256 => Deployment) public deployments;
    
    // FIX: Track deployed amounts per solver per protocol for accurate yield distribution
    mapping(address => mapping(address => uint256)) public solverProtocolDeployment;
    
    // Optimized: EnumerableSet for O(1) lookups
    mapping(address => EnumerableSet.AddressSet) private solverPreferredProtocols;
    mapping(address => EnumerableSet.AddressSet) private protocolToSolvers; // Reverse mapping (all solvers who prefer this protocol)
    
    // FIX #2: Track only solvers with ACTIVE deployments (prevents gas griefing in recordYield)
    mapping(address => EnumerableSet.AddressSet) private activeProtocolSolvers; // Only solvers with deployment > 0
    
    // Store protocol metadata separately (cheaper than in struct)
    mapping(address => string) public protocolNames;
    mapping(address => string) public protocolChains;
    
    // Solver deployment tracking for pagination
    mapping(address => uint256[]) private solverDeploymentIds;

    // Arrays
    address[] public solverList;
    address[] public protocolList;

    // Counters
    uint256 public totalSolvers;
    // FIX: Removed totalPoolBalance - use getTotalPoolBalance() view function instead
    uint256 public totalDeployed; // Total deployed to protocols
    uint256 public totalIdleBalance; // Total idle across all solvers
    uint256 public deploymentCounter;
    uint256 public totalPlatformEarnings;

    // ============================================
    // EVENTS
    // ============================================

    event SolverDeposited(
        address indexed solver,
        uint256 amount,
        uint16 feeRate,
        address[] preferredProtocols
    );

    event SolverWithdrew(
        address indexed solver,
        uint256 amount,
        uint256 remainingBalance
    );

    event FeeRateUpdateRequested(
        address indexed solver,
        uint16 oldFeeRate,
        uint16 newFeeRate,
        uint256 effectiveTime
    );

    event FeeRateUpdated(
        address indexed solver,
        uint16 oldFeeRate,
        uint16 newFeeRate
    );

    event PreferredProtocolsUpdated(
        address indexed solver,
        address[] protocols
    );

    event FundsDeployed(
        uint256 indexed deploymentId,
        address indexed solver,
        address indexed protocol,
        uint256 amount,
        uint16 lockedFeeRate
    );

    event FundsReturned(
        uint256 indexed deploymentId,
        address indexed protocol,
        uint256 amount
    );

    event YieldRecorded(
        address indexed protocol,
        uint256 totalYield,
        uint256 platformFee,
        uint256 totalSolverFees,
        uint256 userYield
    );

    event FeeClaimed(address indexed solver, uint256 amount);

    event ProtocolWhitelisted(
        address indexed protocol,
        string name,
        string chain,
        uint256 baseAPY,
        uint16 platformFee
    );

    event ProtocolAPYUpdated(
        address indexed protocol,
        uint256 oldAPY,
        uint256 newAPY,
        uint16 newPlatformFee
    );

    event ProtocolRemoved(address indexed protocol);

    event PlatformEarningsWithdrawn(address indexed recipient, uint256 amount);

    // ============================================
    // CONSTRUCTOR
    // ============================================

    constructor(
        address _usdcToken,
        address _platformTreasury
    ) {
        require(_usdcToken != address(0), "Invalid USDC address");
        require(_platformTreasury != address(0), "Invalid treasury address");
        USDC = IERC20(_usdcToken);
        platformTreasury = _platformTreasury;

        // Grant roles to deployer (msg.sender)
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(PLATFORM_ROLE, msg.sender);
        _grantRole(PROTOCOL_MANAGER_ROLE, msg.sender);
    }

    // ============================================
    // SOLVER FUNCTIONS
    // ============================================

    /**
     * @notice Solver deposits USDC and sets their parameters
     * @param amount Amount of USDC to deposit (6 decimals)
     * @param feeRate Fee rate in basis points (10-500 = 0.1%-5%)
     * @param preferredProtocols List of protocol addresses solver wants funds deployed to
     */
    function deposit(
        uint256 amount,
        uint16 feeRate,
        address[] calldata preferredProtocols
    ) external nonReentrant whenNotPaused {
        require(amount >= minDeposit, "Below minimum deposit");
        require(
            feeRate >= MIN_SOLVER_FEE && feeRate <= MAX_SOLVER_FEE,
            "Invalid fee rate"
        );
        require(
            preferredProtocols.length > 0 && preferredProtocols.length <= MAX_PREFERRED_PROTOCOLS,
            "Invalid protocol count"
        );

        // Validate all preferred protocols are whitelisted
        for (uint i = 0; i < preferredProtocols.length; i++) {
            require(
                protocols[preferredProtocols[i]].isWhitelisted,
                "Protocol not whitelisted"
            );
        }

        Solver storage solver = solvers[msg.sender];

        // If new solver
        if (!solver.isActive) {
            solver.isActive = true;
            solver.joinedAt = block.timestamp;
            solver.feeRate = feeRate;
            solver.feeRateChangeTime = block.timestamp; // Can change immediately on first deposit
            solverList.push(msg.sender);
            totalSolvers++;
            
            // Add preferred protocols to EnumerableSet
            for (uint i = 0; i < preferredProtocols.length; i++) {
                solverPreferredProtocols[msg.sender].add(preferredProtocols[i]);
                protocolToSolvers[preferredProtocols[i]].add(msg.sender);
            }
        }

        // Transfer USDC from solver
        USDC.safeTransferFrom(msg.sender, address(this), amount);

        // Update balances
        solver.totalDeposited += amount;
        solver.idleBalance += amount;
        totalIdleBalance += amount; // FIX: Track total idle

        emit SolverDeposited(msg.sender, amount, feeRate, preferredProtocols);
    }

    /**
     * @notice Solver requests fee rate update (with cooldown)
     * @param newFeeRate New fee rate in basis points
     */
    function requestFeeRateUpdate(uint16 newFeeRate) external {
        require(solvers[msg.sender].isActive, "Not an active solver");
        require(
            newFeeRate >= MIN_SOLVER_FEE && newFeeRate <= MAX_SOLVER_FEE,
            "Invalid fee rate"
        );

        Solver storage solver = solvers[msg.sender];
        require(
            block.timestamp >= solver.feeRateChangeTime,
            "Fee rate change on cooldown"
        );

        uint16 oldFeeRate = solver.feeRate;
        solver.pendingFeeRate = newFeeRate;
        solver.feeRateChangeTime = block.timestamp + FEE_RATE_CHANGE_DELAY;

        emit FeeRateUpdateRequested(
            msg.sender,
            oldFeeRate,
            newFeeRate,
            solver.feeRateChangeTime
        );
    }

    /**
     * @notice Apply pending fee rate update after cooldown
     */
    function applyFeeRateUpdate() external {
        Solver storage solver = solvers[msg.sender];
        require(solver.isActive, "Not an active solver");
        require(solver.pendingFeeRate > 0, "No pending fee rate");
        require(
            block.timestamp >= solver.feeRateChangeTime,
            "Cooldown not expired"
        );

        uint16 oldFeeRate = solver.feeRate;
        solver.feeRate = solver.pendingFeeRate;
        solver.pendingFeeRate = 0;

        emit FeeRateUpdated(msg.sender, oldFeeRate, solver.feeRate);
    }

    /**
     * @notice Solver updates their preferred protocols
     * @param newProtocols New list of preferred protocol addresses
     */
    function updatePreferredProtocols(
        address[] calldata newProtocols
    ) external {
        require(solvers[msg.sender].isActive, "Not an active solver");
        require(
            newProtocols.length > 0 && newProtocols.length <= MAX_PREFERRED_PROTOCOLS,
            "Invalid protocol count"
        );

        // Validate all protocols are whitelisted
        for (uint i = 0; i < newProtocols.length; i++) {
            require(
                protocols[newProtocols[i]].isWhitelisted,
                "Protocol not whitelisted"
            );
        }

        // Clear old preferences and update reverse mapping
        EnumerableSet.AddressSet storage oldPrefs = solverPreferredProtocols[msg.sender];
        while (oldPrefs.length() > 0) {
            address oldProtocol = oldPrefs.at(0);
            oldPrefs.remove(oldProtocol);
            protocolToSolvers[oldProtocol].remove(msg.sender);
        }

        // Add new preferences
        for (uint i = 0; i < newProtocols.length; i++) {
            solverPreferredProtocols[msg.sender].add(newProtocols[i]);
            protocolToSolvers[newProtocols[i]].add(msg.sender);
        }

        emit PreferredProtocolsUpdated(msg.sender, newProtocols);
    }

    /**
     * @notice Solver withdraws idle funds (not deployed)
     * @param amount Amount to withdraw
     */
    function withdraw(uint256 amount) external nonReentrant {
        Solver storage solver = solvers[msg.sender];
        require(solver.isActive, "Not an active solver");
        require(amount > 0, "Amount must be greater than 0");
        require(solver.idleBalance >= amount, "Insufficient idle balance");

        // Update balances
        solver.idleBalance -= amount;
        totalIdleBalance -= amount; // FIX: Track total idle

        // Transfer USDC back to solver
        USDC.safeTransfer(msg.sender, amount);

        emit SolverWithdrew(msg.sender, amount, solver.idleBalance);
    }

    /**
     * @notice Solver claims accumulated fees
     */
    function claimFees() external nonReentrant {
        Solver storage solver = solvers[msg.sender];
        require(solver.isActive, "Not an active solver");

        uint256 fees = solver.earnedFees;
        require(fees > 0, "No fees to claim");

        solver.earnedFees = 0;

        // Transfer fees to solver
        USDC.safeTransfer(msg.sender, fees);

        emit FeeClaimed(msg.sender, fees);
    }

    /**
     * @notice Get solver information
     * @param solverAddress Address of the solver
     */
    function getSolverInfo(
        address solverAddress
    )
        external
        view
        returns (
            uint256 totalDeposited,
            uint256 idleBalance,
            uint256 deployedBalance,
            uint256 earnedFees,
            uint16 feeRate,
            uint16 pendingFeeRate,
            uint256 feeRateChangeTime,
            bool isActive,
            address[] memory preferredProtocols
        )
    {
        Solver storage solver = solvers[solverAddress];
        
        // Cache the EnumerableSet reference to avoid stack too deep
        EnumerableSet.AddressSet storage protocols = solverPreferredProtocols[solverAddress];
        uint256 length = protocols.length();
        preferredProtocols = new address[](length);
        for (uint i = 0; i < length; i++) {
            preferredProtocols[i] = protocols.at(i);
        }
        
        return (
            solver.totalDeposited,
            solver.idleBalance,
            solver.deployedBalance,
            solver.earnedFees,
            solver.feeRate,
            solver.pendingFeeRate,
            solver.feeRateChangeTime,
            solver.isActive,
            preferredProtocols
        );
    }

    /**
     * @notice Solver can deactivate themselves when all balances are zero
     * @dev FIX #3: Allows solvers to clean up and prevent solverList pollution
     */
    function deactivateSolver() external {
        Solver storage solver = solvers[msg.sender];
        require(solver.isActive, "Already inactive");
        require(solver.idleBalance == 0, "Must withdraw all idle balance");
        require(solver.deployedBalance == 0, "Must return all deployed balance");
        require(solver.earnedFees == 0, "Must claim all fees");
        
        solver.isActive = false;
        
        // Note: We keep solver in solverList for historical purposes
        // Frontend should filter by isActive flag
    }

    /**
     * @notice Get solvers that support a specific protocol (paginated)
     * @param protocolAddress Protocol to check
     * @param offset Starting index for pagination
     * @param limit Maximum number of results to return
     */
    function getSolversByProtocol(
        address protocolAddress,
        uint256 offset,
        uint256 limit
    )
        external
        view
        returns (
            address[] memory solverAddresses,
            uint16[] memory feeRates,
            uint256[] memory availableBalances,
            uint256 total
        )
    {
        require(
            protocols[protocolAddress].isWhitelisted,
            "Protocol not whitelisted"
        );

        EnumerableSet.AddressSet storage supportingSolvers = protocolToSolvers[protocolAddress];
        total = supportingSolvers.length();
        
        if (offset >= total) {
            return (new address[](0), new uint16[](0), new uint256[](0), total);
        }
        
        uint256 end = offset + limit;
        if (end > total) {
            end = total;
        }
        
        uint256 resultCount = end - offset;
        solverAddresses = new address[](resultCount);
        feeRates = new uint16[](resultCount);
        availableBalances = new uint256[](resultCount);
        
        for (uint256 i = 0; i < resultCount; i++) {
            address solverAddr = supportingSolvers.at(offset + i);
            Solver storage solver = solvers[solverAddr];
            
            if (solver.isActive) {
                solverAddresses[i] = solverAddr;
                feeRates[i] = solver.feeRate;
                availableBalances[i] = solver.idleBalance;
            }
        }

        return (solverAddresses, feeRates, availableBalances, total);
    }

    /**
     * @notice Find best solver for a protocol (lowest fee + has liquidity)
     * @param protocolAddress Protocol address
     * @param requiredAmount Amount needed
     */
    function getBestSolver(
        address protocolAddress,
        uint256 requiredAmount
    ) external view returns (address bestSolver, uint16 bestFeeRate) {
        require(
            protocols[protocolAddress].isWhitelisted,
            "Protocol not whitelisted"
        );

        bestSolver = address(0);
        bestFeeRate = type(uint16).max;

        EnumerableSet.AddressSet storage supportingSolvers = protocolToSolvers[protocolAddress];
        uint256 length = supportingSolvers.length();
        
        for (uint i = 0; i < length; i++) {
            address solverAddr = supportingSolvers.at(i);
            Solver storage solver = solvers[solverAddr];
            
            if (!solver.isActive) continue;
            if (solver.idleBalance < requiredAmount) continue;

            if (solver.feeRate < bestFeeRate) {
                bestSolver = solverAddr;
                bestFeeRate = solver.feeRate;
            }
        }

        return (bestSolver, bestFeeRate);
    }

    /**
     * @notice Calculate net APY for user
     * @param protocolAddress Protocol address
     * @param solverAddress Solver address
     */
    function getNetAPY(
        address protocolAddress,
        address solverAddress
    )
        external
        view
        returns (
            uint256 baseAPY,
            uint16 solverFee,
            uint16 platformFee,
            uint256 netAPY
        )
    {
        Protocol storage protocol = protocols[protocolAddress];
        Solver storage solver = solvers[solverAddress];

        require(protocol.isWhitelisted, "Protocol not whitelisted");
        require(solver.isActive, "Solver not active");

        baseAPY = protocol.baseAPY;
        solverFee = solver.feeRate;
        platformFee = protocol.platformFee;

        // Calculate net APY in basis points
        uint256 totalFees = uint256(solverFee) + uint256(platformFee);
        netAPY = baseAPY > totalFees ? baseAPY - totalFees : 0;

        return (baseAPY, solverFee, platformFee, netAPY);
    }

    /**
     * @notice Get deployment history for a solver (paginated)
     * @param solverAddress Solver address
     * @param offset Starting index
     * @param limit Maximum results
     */
    function getDeploymentHistory(
        address solverAddress,
        uint256 offset,
        uint256 limit
    )
        external
        view
        returns (
            uint256[] memory deploymentIds,
            address[] memory protocolAddresses,
            uint256[] memory amounts,
            uint256[] memory timestamps,
            bool[] memory activeStatus,
            uint256 total
        )
    {
        uint256[] storage solverDeployments = solverDeploymentIds[solverAddress];
        total = solverDeployments.length;
        
        if (offset >= total) {
            return (
                new uint256[](0),
                new address[](0),
                new uint256[](0),
                new uint256[](0),
                new bool[](0),
                total
            );
        }
        
        uint256 end = offset + limit;
        if (end > total) {
            end = total;
        }
        
        uint256 resultCount = end - offset;
        deploymentIds = new uint256[](resultCount);
        protocolAddresses = new address[](resultCount);
        amounts = new uint256[](resultCount);
        timestamps = new uint256[](resultCount);
        activeStatus = new bool[](resultCount);

        for (uint256 i = 0; i < resultCount; i++) {
            uint256 deploymentId = solverDeployments[offset + i];
            Deployment storage deployment = deployments[deploymentId];
            
            deploymentIds[i] = deploymentId;
            protocolAddresses[i] = deployment.protocol;
            amounts[i] = deployment.amount;
            timestamps[i] = deployment.timestamp;
            activeStatus[i] = deployment.isActive;
        }

        return (
            deploymentIds,
            protocolAddresses,
            amounts,
            timestamps,
            activeStatus,
            total
        );
    }

    // ============================================
    // PLATFORM FUNCTIONS
    // ============================================

    /**
     * @notice Platform deploys solver funds to a protocol
     * @param solverAddress Solver whose funds to deploy
     * @param protocolAddress Protocol to deploy to
     * @param amount Amount to deploy
     * @dev FIX: Funds go to platformTreasury, not protocol directly
     */
    function deployToProtocol(
        address solverAddress,
        address protocolAddress,
        uint256 amount
    )
        external
        onlyRole(PLATFORM_ROLE)
        nonReentrant
        returns (uint256 deploymentId)
    {
        Solver storage solver = solvers[solverAddress];
        Protocol storage protocol = protocols[protocolAddress];

        require(solver.isActive, "Solver not active");
        require(protocol.isWhitelisted, "Protocol not whitelisted");
        require(solver.idleBalance >= amount, "Insufficient solver balance");
        require(amount > 0, "Amount must be greater than 0");

        // Check if protocol is in solver's preferred list (O(1) lookup)
        require(
            solverPreferredProtocols[solverAddress].contains(protocolAddress),
            "Protocol not in solver's preferred list"
        );

        // Update balances
        solver.idleBalance -= amount;
        solver.deployedBalance += amount;
        protocol.totalDeployed += amount;
        totalDeployed += amount;
        totalIdleBalance -= amount; // FIX: Track idle balance
        
        // FIX: Track deployment per solver per protocol
        uint256 previousDeployment = solverProtocolDeployment[solverAddress][protocolAddress];
        solverProtocolDeployment[solverAddress][protocolAddress] += amount;
        
        // FIX #2: Add to active solvers if this is first deployment
        if (previousDeployment == 0) {
            activeProtocolSolvers[protocolAddress].add(solverAddress);
        }

        // Record deployment with LOCKED fee rate
        deploymentId = deploymentCounter++;
        deployments[deploymentId] = Deployment({
            solver: solverAddress,
            protocol: protocolAddress,
            amount: amount,
            timestamp: block.timestamp,
            lockedFeeRate: solver.feeRate, // FIX: Lock fee rate at deployment time
            isActive: true
        });
        
        // Track deployment for solver
        solverDeploymentIds[solverAddress].push(deploymentId);

        // FIX: Transfer USDC to platformTreasury (custodian), not protocol
        USDC.safeTransfer(platformTreasury, amount);

        emit FundsDeployed(
            deploymentId,
            solverAddress,
            protocolAddress,
            amount,
            solver.feeRate
        );

        return deploymentId;
    }

    /**
     * @notice Batch deploy to multiple solvers at once
     * @param requests Array of deployment requests
     * @dev FIX: Added zero-amount check per request
     */
    function batchDeploy(
        DeploymentRequest[] calldata requests
    )
        external
        onlyRole(PLATFORM_ROLE)
        nonReentrant
        returns (uint256[] memory deploymentIds)
    {
        deploymentIds = new uint256[](requests.length);

        for (uint i = 0; i < requests.length; i++) {
            // FIX: Check for zero amount
            require(requests[i].amount > 0, "Amount must be greater than 0");
            
            Solver storage solver = solvers[requests[i].solver];
            Protocol storage protocol = protocols[requests[i].protocol];

            require(solver.isActive, "Solver not active");
            require(protocol.isWhitelisted, "Protocol not whitelisted");
            require(
                solver.idleBalance >= requests[i].amount,
                "Insufficient solver balance"
            );

            // Check if protocol is in solver's preferred list (O(1) lookup)
            require(
                solverPreferredProtocols[requests[i].solver].contains(requests[i].protocol),
                "Protocol not in solver's preferred list"
            );

            // Update balances
            solver.idleBalance -= requests[i].amount;
            solver.deployedBalance += requests[i].amount;
            protocol.totalDeployed += requests[i].amount;
            totalDeployed += requests[i].amount;
            totalIdleBalance -= requests[i].amount; // FIX: Track idle balance
            
            // FIX: Track deployment per solver per protocol
            uint256 previousDeployment = solverProtocolDeployment[requests[i].solver][requests[i].protocol];
            solverProtocolDeployment[requests[i].solver][requests[i].protocol] += requests[i].amount;
            
            // FIX #2: Add to active solvers if this is first deployment
            if (previousDeployment == 0) {
                activeProtocolSolvers[requests[i].protocol].add(requests[i].solver);
            }

            // Record deployment with LOCKED fee rate
            uint256 deploymentId = deploymentCounter++;
            deployments[deploymentId] = Deployment({
                solver: requests[i].solver,
                protocol: requests[i].protocol,
                amount: requests[i].amount,
                timestamp: block.timestamp,
                lockedFeeRate: solver.feeRate, // FIX: Lock fee rate
                isActive: true
            });

            deploymentIds[i] = deploymentId;
            
            // Track deployment for solver
            solverDeploymentIds[requests[i].solver].push(deploymentId);

            // FIX: Transfer USDC to platformTreasury
            USDC.safeTransfer(platformTreasury, requests[i].amount);

            emit FundsDeployed(
                deploymentId,
                requests[i].solver,
                requests[i].protocol,
                requests[i].amount,
                solver.feeRate
            );
        }

        return deploymentIds;
    }

    /**
     * @notice Platform returns funds from protocol back to pool
     * @param deploymentId ID of the deployment to return
     * @param amount Amount being returned
     * @dev FIX: Funds come from platformTreasury, not protocol
     */
    function returnFromProtocol(
        uint256 deploymentId,
        uint256 amount
    ) external onlyRole(PLATFORM_ROLE) nonReentrant {
        Deployment storage deployment = deployments[deploymentId];
        require(deployment.isActive, "Deployment not active");
        require(amount <= deployment.amount, "Amount exceeds deployment");
        require(amount > 0, "Amount must be greater than 0");

        Solver storage solver = solvers[deployment.solver];
        Protocol storage protocol = protocols[deployment.protocol];

        // Update balances
        solver.deployedBalance -= amount;
        solver.idleBalance += amount;
        protocol.totalDeployed -= amount;
        totalDeployed -= amount;
        totalIdleBalance += amount; // FIX: Track idle balance
        
        // FIX: Update tracked deployment
        solverProtocolDeployment[deployment.solver][deployment.protocol] -= amount;
        
        // FIX #2: Remove from active solvers if deployment goes to zero
        if (solverProtocolDeployment[deployment.solver][deployment.protocol] == 0) {
            activeProtocolSolvers[deployment.protocol].remove(deployment.solver);
        }

        // If fully returned, mark as inactive
        if (amount == deployment.amount) {
            deployment.isActive = false;
        } else {
            deployment.amount -= amount;
        }

        // FIX: Transfer USDC back from platformTreasury (not protocol)
        USDC.safeTransferFrom(platformTreasury, address(this), amount);

        emit FundsReturned(deploymentId, deployment.protocol, amount);
    }

    /**
     * @notice Platform records yield earned and distributes fees
     * @param protocolAddress Protocol that earned yield
     * @param totalYield Total yield earned (100% of yield)
     * @dev FIX: Uses on-chain deployment tracking instead of trusting calldata
     */
    function recordYield(
        address protocolAddress,
        uint256 totalYield
    ) external onlyRole(PLATFORM_ROLE) nonReentrant {
        require(
            protocols[protocolAddress].isWhitelisted,
            "Protocol not whitelisted"
        );
        require(totalYield > 0, "Yield must be greater than 0");

        Protocol storage protocol = protocols[protocolAddress];
        protocol.totalYieldEarned += totalYield;

        uint256 totalSolverFees = 0;
        uint256 totalPlatformFee = 0;

        // FIX #2: Get ACTIVE solvers only (prevents gas griefing)
        EnumerableSet.AddressSet storage activeSolvers = activeProtocolSolvers[protocolAddress];
        uint256 solverCount = activeSolvers.length();
        
        // Calculate total deployed to this protocol
        uint256 totalProtocolDeployment = protocol.totalDeployed;
        require(totalProtocolDeployment > 0, "No active deployments");

        // Distribute fees to solvers proportionally based on on-chain data
        for (uint i = 0; i < solverCount; i++) {
            address solverAddr = activeSolvers.at(i);
            Solver storage solver = solvers[solverAddr];
            
            // FIX: Use on-chain tracked deployment amount
            uint256 solverDeployedAmount = solverProtocolDeployment[solverAddr][protocolAddress];
            
            // Note: No need to check for zero since activeProtocolSolvers only contains non-zero deployments
            if (!solver.isActive) continue;

            // Calculate this solver's share of yield based on their deployment
            uint256 solverYieldShare = (totalYield * solverDeployedAmount) /
                totalProtocolDeployment;

            // Calculate solver's fee using their CURRENT fee rate
            // (Deployments have locked rates, but yield distribution uses current)
            uint256 solverFee = (solverYieldShare * solver.feeRate) /
                FEE_DENOMINATOR;

            // Calculate platform's fee
            uint256 platformFee = (solverYieldShare * protocol.platformFee) /
                FEE_DENOMINATOR;

            solver.earnedFees += solverFee;
            totalSolverFees += solverFee;
            totalPlatformFee += platformFee;
        }

        totalPlatformEarnings += totalPlatformFee;
        uint256 userYield = totalYield - totalSolverFees - totalPlatformFee;

        // Transfer yield to contract from platformTreasury
        USDC.safeTransferFrom(platformTreasury, address(this), totalYield);

        emit YieldRecorded(
            protocolAddress,
            totalYield,
            totalPlatformFee,
            totalSolverFees,
            userYield
        );
    }

    // ============================================
    // PROTOCOL MANAGEMENT
    // ============================================

    /**
     * @notice Whitelist a new protocol
     * @param protocolAddress Address of the protocol (must be our adapter contract)
     * @param name Name of the protocol
     * @param chain Chain name (e.g., "Ethereum", "Arbitrum")
     * @param baseAPY Base APY in basis points (800 = 8%)
     */
    function whitelistProtocol(
        address protocolAddress,
        string calldata name,
        string calldata chain,
        uint256 baseAPY
    ) external onlyRole(PROTOCOL_MANAGER_ROLE) {
        require(protocolAddress != address(0), "Invalid protocol address");
        require(
            !protocols[protocolAddress].isWhitelisted,
            "Already whitelisted"
        );
        require(baseAPY > 0, "Invalid APY");

        // Calculate platform fee based on APY
        uint16 platformFee = calculatePlatformFee(baseAPY);

        protocols[protocolAddress] = Protocol({
            nameHash: keccak256(bytes(name)),
            chainHash: keccak256(bytes(chain)),
            protocolAddress: protocolAddress,
            isWhitelisted: true,
            totalDeployed: 0,
            totalYieldEarned: 0,
            baseAPY: baseAPY,
            platformFee: platformFee,
            addedAt: block.timestamp
        });
        
        // Store metadata separately
        protocolNames[protocolAddress] = name;
        protocolChains[protocolAddress] = chain;

        protocolList.push(protocolAddress);

        emit ProtocolWhitelisted(
            protocolAddress,
            name,
            chain,
            baseAPY,
            platformFee
        );
    }

    /**
     * @notice Update protocol's APY (and recalculate platform fee)
     * @param protocolAddress Protocol address
     * @param newAPY New APY in basis points
     */
    function updateProtocolAPY(
        address protocolAddress,
        uint256 newAPY
    ) external onlyRole(PROTOCOL_MANAGER_ROLE) {
        require(
            protocols[protocolAddress].isWhitelisted,
            "Protocol not whitelisted"
        );
        require(newAPY > 0, "Invalid APY");

        Protocol storage protocol = protocols[protocolAddress];
        uint256 oldAPY = protocol.baseAPY;

        protocol.baseAPY = newAPY;
        protocol.platformFee = calculatePlatformFee(newAPY);

        emit ProtocolAPYUpdated(
            protocolAddress,
            oldAPY,
            newAPY,
            protocol.platformFee
        );
    }

    /**
     * @notice Remove a protocol from whitelist
     * @param protocolAddress Address of the protocol
     */
    function removeProtocol(
        address protocolAddress
    ) external onlyRole(PROTOCOL_MANAGER_ROLE) {
        require(
            protocols[protocolAddress].isWhitelisted,
            "Protocol not whitelisted"
        );
        require(
            protocols[protocolAddress].totalDeployed == 0,
            "Protocol has active deployments"
        );

        protocols[protocolAddress].isWhitelisted = false;

        emit ProtocolRemoved(protocolAddress);
    }

    /**
     * @notice Get protocol information
     * @param protocolAddress Address of the protocol
     */
    function getProtocolInfo(
        address protocolAddress
    )
        external
        view
        returns (
            string memory name,
            string memory chain,
            bool isWhitelisted,
            uint256 totalDeployed,
            uint256 totalYieldEarned,
            uint256 baseAPY,
            uint16 platformFee
        )
    {
        Protocol storage protocol = protocols[protocolAddress];
        return (
            protocolNames[protocolAddress],
            protocolChains[protocolAddress],
            protocol.isWhitelisted,
            protocol.totalDeployed,
            protocol.totalYieldEarned,
            protocol.baseAPY,
            protocol.platformFee
        );
    }

    /**
     * @notice Calculate platform fee based on APY
     * @param baseAPY Base APY in basis points
     */
    function calculatePlatformFee(
        uint256 baseAPY
    ) public pure returns (uint16) {
        if (baseAPY >= 800) {
            // 8%+ APY
            return 50; // 0.5% platform fee
        } else if (baseAPY >= 500) {
            // 5-8% APY
            return 30; // 0.3% platform fee
        } else {
            // <5% APY
            return 15; // 0.15% platform fee
        }
    }

    // ============================================
    // VIEW FUNCTIONS
    // ============================================

    /**
     * @notice Get all whitelisted protocols
     */
    function getAllProtocols() external view returns (address[] memory) {
        return protocolList;
    }

    /**
     * @notice Get all active solvers
     */
    function getAllSolvers() external view returns (address[] memory) {
        return solverList;
    }

    /**
     * @notice Get total number of solvers
     */
    function getTotalSolvers() external view returns (uint256) {
        return totalSolvers;
    }

    /**
     * @notice Get total pool balance (idle + deployed + platform earnings)
     * @dev FIX: Calculated view function instead of tracked state variable
     */
    function getTotalPoolBalance() external view returns (uint256) {
        return totalIdleBalance + totalDeployed + totalPlatformEarnings;
    }
    
    /**
     * @notice Get total idle balance across all solvers
     */
    function getTotalIdleBalance() external view returns (uint256) {
        return totalIdleBalance;
    }

    /**
     * @notice Get total deployed across all protocols
     */
    function getTotalDeployed() external view returns (uint256) {
        return totalDeployed;
    }

    /**
     * @notice Get total platform earnings
     */
    function getTotalPlatformEarnings() external view returns (uint256) {
        return totalPlatformEarnings;
    }

    /**
     * @notice Calculate fees for a given yield amount
     * @param yieldAmount Total yield earned
     * @param solverFeeRate Solver's fee rate
     * @param platformFeeRate Platform's fee rate
     */
    function calculateFees(
        uint256 yieldAmount,
        uint16 solverFeeRate,
        uint16 platformFeeRate
    )
        public
        pure
        returns (uint256 solverFee, uint256 platformFee, uint256 userYield)
    {
        solverFee = (yieldAmount * solverFeeRate) / FEE_DENOMINATOR;
        platformFee = (yieldAmount * platformFeeRate) / FEE_DENOMINATOR;
        userYield = yieldAmount - solverFee - platformFee;

        return (solverFee, platformFee, userYield);
    }
    
    /**
     * @notice Check if solver supports a protocol
     * @param solverAddress Solver address
     * @param protocolAddress Protocol address
     */
    function solverSupportsProtocol(
        address solverAddress,
        address protocolAddress
    ) external view returns (bool) {
        return solverPreferredProtocols[solverAddress].contains(protocolAddress);
    }
    
    /**
     * @notice Get count of solvers supporting a protocol
     * @param protocolAddress Protocol address
     */
    function getProtocolSolverCount(
        address protocolAddress
    ) external view returns (uint256) {
        return protocolToSolvers[protocolAddress].length();
    }
    
    /**
     * @notice Get solver's deployed amount in a specific protocol
     * @param solverAddress Solver address
     * @param protocolAddress Protocol address
     */
    function getSolverProtocolDeployment(
        address solverAddress,
        address protocolAddress
    ) external view returns (uint256) {
        return solverProtocolDeployment[solverAddress][protocolAddress];
    }
    
    /**
     * @notice Get count of active solvers in a protocol
     * @param protocolAddress Protocol address
     * @dev FIX #2: Returns only solvers with non-zero deployments
     */
    function getActiveProtocolSolverCount(
        address protocolAddress
    ) external view returns (uint256) {
        return activeProtocolSolvers[protocolAddress].length();
    }

    // ============================================
    // ADMIN FUNCTIONS
    // ============================================

    /**
     * @notice Emergency pause
     */
    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    /**
     * @notice Resume operations
     */
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice Set minimum deposit amount
     * @param _minDeposit New minimum deposit
     */
    function setMinDeposit(
        uint256 _minDeposit
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_minDeposit > 0, "Invalid minimum deposit");
        minDeposit = _minDeposit;
    }
    
    /**
     * @notice Update platform treasury address
     * @param _newTreasury New treasury address
     */
    function setPlatformTreasury(
        address _newTreasury
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_newTreasury != address(0), "Invalid treasury address");
        platformTreasury = _newTreasury;
    }

    /**
     * @notice Withdraw platform earnings
     * @param recipient Address to receive earnings
     * @param amount Amount to withdraw
     */
    function withdrawPlatformEarnings(
        address recipient,
        uint256 amount
    ) external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
        require(recipient != address(0), "Invalid recipient");
        require(amount > 0, "Amount must be greater than 0");
        require(amount <= totalPlatformEarnings, "Exceeds platform earnings");

        totalPlatformEarnings -= amount;

        USDC.safeTransfer(recipient, amount);

        emit PlatformEarningsWithdrawn(recipient, amount);
    }

    /**
     * @notice Emergency: Withdraw accidentally sent tokens (not USDC in pool)
     * @param token Token address
     * @param amount Amount to withdraw
     */
    function withdrawStuckTokens(
        address token,
        uint256 amount
    ) external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
        require(token != address(USDC), "Cannot withdraw pool USDC");
        require(amount > 0, "Amount must be greater than 0");

        IERC20(token).safeTransfer(msg.sender, amount);
    }

    /**
     * @notice Get contract version
     */
    function version() external pure returns (string memory) {
        return "2.1.0-bugfixes";
    }
}
