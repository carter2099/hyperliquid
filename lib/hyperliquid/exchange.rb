# frozen_string_literal: true

require 'bigdecimal'
require 'json'

module Hyperliquid
  # Exchange API client for write operations (orders, cancels, etc.)
  # Requires a private key for signing transactions
  class Exchange
    # Default slippage for market orders (5%)
    DEFAULT_SLIPPAGE = 0.05

    # Spot assets have indices >= 10000
    SPOT_ASSET_THRESHOLD = 10_000

    # Initialize the exchange client
    # @param client [Hyperliquid::Client] HTTP client
    # @param signer [Hyperliquid::Signing::Signer] EIP-712 signer
    # @param info [Hyperliquid::Info] Info API client for metadata
    # @param testnet [Boolean] Whether targeting testnet (default: false)
    # @param expires_after [Integer, nil] Optional global expiration timestamp
    def initialize(client:, signer:, info:, testnet: false, expires_after: nil)
      @client = client
      @signer = signer
      @info = info
      @testnet = testnet
      @expires_after = expires_after
      @asset_cache = nil
    end

    # Get the wallet address
    # @return [String] Checksummed Ethereum address
    def address
      @signer.address
    end

    # Redacted representation: never exposes the signer's private key.
    # @return [String]
    def inspect
      "#<#{self.class.name} address=#{address} testnet=#{@testnet} expires_after=#{@expires_after.inspect}>"
    end

    # Place a single order
    # @param coin [String] Asset symbol (e.g., "BTC")
    # @param is_buy [Boolean] True for buy, false for sell
    # @param size [String, Numeric] Order size
    # @param limit_px [String, Numeric] Limit price
    # @param order_type [Hash] Order type config (default: { limit: { tif: "Gtc" } })
    # @param reduce_only [Boolean] Reduce-only flag (default: false)
    # @param cloid [Cloid, String, nil] Client order ID (optional)
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @param builder [Hash, nil] Builder fee config { b: "0xaddress", f: fee_in_tenths_of_bp } (optional)
    # @return [Hash] Order response
    def order(coin:, is_buy:, size:, limit_px:, order_type: { limit: { tif: 'Gtc' } },
              reduce_only: false, cloid: nil, vault_address: nil, builder: nil)
      nonce = timestamp_ms

      order_wire = build_order_wire(
        coin: coin,
        is_buy: is_buy,
        size: size,
        limit_px: limit_px,
        order_type: order_type,
        reduce_only: reduce_only,
        cloid: cloid
      )

      action = {
        type: 'order',
        orders: [order_wire],
        grouping: 'na'
      }
      action[:builder] = normalize_builder(builder) if builder

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Place multiple orders in a batch
    # @param orders [Array<Hash>] Array of order hashes with keys:
    #   :coin, :is_buy, :size, :limit_px, :order_type, :reduce_only, :cloid
    # @param grouping [String] Order grouping ("na", "normalTpsl", "positionTpsl")
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @param builder [Hash, nil] Builder fee config { b: "0xaddress", f: fee_in_tenths_of_bp } (optional)
    # @return [Hash] Bulk order response
    def bulk_orders(orders:, grouping: 'na', vault_address: nil, builder: nil)
      nonce = timestamp_ms

      order_wires = orders.map do |o|
        build_order_wire(
          coin: o[:coin],
          is_buy: o[:is_buy],
          size: o[:size],
          limit_px: o[:limit_px],
          order_type: o[:order_type] || { limit: { tif: 'Gtc' } },
          reduce_only: o[:reduce_only] || false,
          cloid: o[:cloid]
        )
      end

      action = {
        type: 'order',
        orders: order_wires,
        grouping: grouping
      }
      action[:builder] = normalize_builder(builder) if builder

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Place a market order (aggressive limit IoC with slippage)
    # @param coin [String] Asset symbol
    # @param is_buy [Boolean] True for buy, false for sell
    # @param size [String, Numeric] Order size
    # @param slippage [Float] Slippage tolerance (default: 0.05 = 5%)
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @param builder [Hash, nil] Builder fee config { b: "0xaddress", f: fee_in_tenths_of_bp } (optional)
    # @return [Hash] Order response
    def market_order(coin:, is_buy:, size:, slippage: DEFAULT_SLIPPAGE, vault_address: nil, builder: nil)
      # Get current mid price (use dex-specific endpoint for HIP-3 assets)
      dex_prefix = extract_dex_prefix(coin)
      mids = dex_prefix ? @info.all_mids(dex: dex_prefix) : @info.all_mids
      mid = mids[coin]&.to_f
      raise ArgumentError, "Unknown asset or no price available: #{coin}" unless mid&.positive?

      # Apply slippage and round to appropriate precision
      slippage_price = calculate_slippage_price(coin, mid, is_buy, slippage)

      order(
        coin: coin,
        is_buy: is_buy,
        size: size,
        limit_px: slippage_price,
        order_type: { limit: { tif: 'Ioc' } },
        vault_address: vault_address,
        builder: builder
      )
    end

    # Cancel a single order by order ID
    # @param coin [String] Asset symbol
    # @param oid [Integer] Order ID
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @param fast [Boolean, nil] Whether to use fast cancel (optional)
    # @return [Hash] Cancel response
    def cancel(coin:, oid:, vault_address: nil, fast: nil)
      nonce = timestamp_ms

      cancel_entry = { a: asset_index(coin), o: oid }
      cancel_entry[:f] = true if fast

      action = {
        type: 'cancel',
        cancels: [cancel_entry]
      }

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Cancel a single order by client order ID
    # @param coin [String] Asset symbol
    # @param cloid [Cloid, String] Client order ID
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @param fast [Boolean, nil] Whether to use fast cancel (optional)
    # @return [Hash] Cancel response
    def cancel_by_cloid(coin:, cloid:, vault_address: nil, fast: nil)
      nonce = timestamp_ms
      cloid_raw = normalize_cloid(cloid)

      cancel_entry = { asset: asset_index(coin), cloid: cloid_raw }
      cancel_entry[:f] = true if fast

      action = {
        type: 'cancelByCloid',
        cancels: [cancel_entry]
      }

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Cancel multiple orders by order ID
    # @param cancels [Array<Hash>] Array of cancel hashes with :coin and :oid
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @return [Hash] Bulk cancel response
    def bulk_cancel(cancels:, vault_address: nil)
      nonce = timestamp_ms

      cancel_wires = cancels.map do |c|
        { a: asset_index(c[:coin]), o: c[:oid] }
      end
      action = { type: 'cancel', cancels: cancel_wires }

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Cancel multiple orders by client order ID
    # @param cancels [Array<Hash>] Array of cancel hashes with :coin and :cloid
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @return [Hash] Bulk cancel by cloid response
    def bulk_cancel_by_cloid(cancels:, vault_address: nil)
      nonce = timestamp_ms

      cancel_wires = cancels.map do |c|
        { asset: asset_index(c[:coin]), cloid: normalize_cloid(c[:cloid]) }
      end
      action = { type: 'cancelByCloid', cancels: cancel_wires }

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Modify a single existing order
    # @param oid [Integer, Cloid, String] Order ID or client order ID to modify
    # @param coin [String] Asset symbol (e.g., "BTC")
    # @param is_buy [Boolean] True for buy, false for sell
    # @param size [String, Numeric] New order size
    # @param limit_px [String, Numeric] New limit price
    # @param order_type [Hash] Order type config (default: { limit: { tif: "Gtc" } })
    # @param reduce_only [Boolean] Reduce-only flag (default: false)
    # @param cloid [Cloid, String, nil] Client order ID for the modified order (optional)
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @param always_place [Boolean, nil] Always place the order even if cancel fails (optional)
    # @return [Hash] Modify response
    def modify_order(oid:, coin:, is_buy:, size:, limit_px:,
                     order_type: { limit: { tif: 'Gtc' } },
                     reduce_only: false, cloid: nil, vault_address: nil, always_place: nil)
      batch_modify(
        modifies: [{
          oid: oid, coin: coin, is_buy: is_buy, size: size,
          limit_px: limit_px, order_type: order_type,
          reduce_only: reduce_only, cloid: cloid,
          always_place: always_place
        }],
        vault_address: vault_address
      )
    end

    # Modify multiple orders at once
    # @param modifies [Array<Hash>] Array of modify hashes with keys:
    #   :oid, :coin, :is_buy, :size, :limit_px, :order_type, :reduce_only, :cloid, :always_place
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @return [Hash] Batch modify response
    def batch_modify(modifies:, vault_address: nil)
      nonce = timestamp_ms

      modify_wires = modifies.map do |m|
        order_wire = build_order_wire(
          coin: m[:coin],
          is_buy: m[:is_buy],
          size: m[:size],
          limit_px: m[:limit_px],
          order_type: m[:order_type] || { limit: { tif: 'Gtc' } },
          reduce_only: m[:reduce_only] || false,
          cloid: m[:cloid]
        )
        entry = { oid: normalize_oid(m[:oid]), order: order_wire }
        entry[:a] = true if m[:always_place]
        entry
      end

      action = {
        type: 'batchModify',
        modifies: modify_wires
      }

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Set cross or isolated leverage for a coin
    # @param coin [String] Asset symbol (perps only)
    # @param leverage [Integer] Leverage value
    # @param is_cross [Boolean] True for cross margin, false for isolated (default: true)
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @return [Hash] Leverage update response
    def update_leverage(coin:, leverage:, is_cross: true, vault_address: nil)
      nonce = timestamp_ms

      action = {
        type: 'updateLeverage',
        asset: asset_index(coin),
        isCross: is_cross,
        leverage: leverage
      }

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Add or remove isolated margin for a position
    # @param coin [String] Asset symbol (perps only)
    # @param amount [Numeric] Amount in USD (positive to add, negative to remove)
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @return [Hash] Margin update response
    def update_isolated_margin(coin:, amount:, vault_address: nil)
      nonce = timestamp_ms

      action = {
        type: 'updateIsolatedMargin',
        asset: asset_index(coin),
        isBuy: true,
        ntli: float_to_usd_int(amount)
      }

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Schedule automatic cancellation of all orders
    # @param time [Integer, nil] UTC timestamp in milliseconds to cancel at (nil removes the scheduled cancel)
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @return [Hash] Schedule cancel response
    def schedule_cancel(time: nil, vault_address: nil)
      nonce = timestamp_ms

      action = { type: 'scheduleCancel' }
      action[:time] = time if time

      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Close a position at market price
    # @param coin [String] Asset symbol (perps only)
    # @param size [Numeric, nil] Size to close (nil = close entire position)
    # @param slippage [Float] Slippage tolerance (default: 5%)
    # @param cloid [Cloid, String, nil] Client order ID (optional)
    # @param vault_address [String, nil] Vault address for vault trading (optional)
    # @param builder [Hash, nil] Builder fee config { b: "0xaddress", f: fee_in_tenths_of_bp } (optional)
    # @return [Hash] Order response
    def market_close(coin:, size: nil, slippage: DEFAULT_SLIPPAGE, cloid: nil, vault_address: nil, builder: nil)
      address = vault_address || @signer.address
      position = find_position(coin, address)
      raise ArgumentError, "No open position found for #{coin}" unless position

      szi = position.dig('position', 'szi').to_f
      is_buy = szi.negative?
      close_size = size || szi.abs
      slippage_price = calculate_slippage_price(coin, get_mid_price(coin), is_buy, slippage)

      order(
        coin: coin, is_buy: is_buy, size: close_size, limit_px: slippage_price,
        order_type: { limit: { tif: 'Ioc' } }, reduce_only: true,
        cloid: cloid, vault_address: vault_address, builder: builder
      )
    end

    # Transfer USDC to another address
    # @param amount [String, Numeric] Amount to send
    # @param destination [String] Destination wallet address
    # @return [Hash] Transfer response
    def usd_send(amount:, destination:)
      nonce = timestamp_ms
      action = {
        type: 'usdSend',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        destination: destination,
        amount: amount.to_s,
        time: nonce
      }
      signature = @signer.sign_user_signed_action(
        { destination: destination, amount: amount.to_s, time: nonce },
        'HyperliquidTransaction:UsdSend',
        Signing::EIP712::USD_SEND_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Transfer a spot token to another address
    # @param amount [String, Numeric] Amount to send
    # @param destination [String] Destination wallet address
    # @param token [String] Token identifier
    # @return [Hash] Transfer response
    def spot_send(amount:, destination:, token:)
      nonce = timestamp_ms
      action = {
        type: 'spotSend',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        destination: destination,
        token: token,
        amount: amount.to_s,
        time: nonce
      }
      signature = @signer.sign_user_signed_action(
        { destination: destination, token: token, amount: amount.to_s, time: nonce },
        'HyperliquidTransaction:SpotSend',
        Signing::EIP712::SPOT_SEND_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Move USDC between perp and spot accounts
    # @param amount [String, Numeric] Amount to transfer
    # @param to_perp [Boolean] True to move to perp, false to move to spot
    # @param sub_account [String, nil] Optional sub-account address (0x-prefixed hex).
    #   When provided, the transfer targets the sub-account rather than the
    #   master account; the suffix ` subaccount:<address>` is appended to the
    #   signed amount string (mirrors TS SDK v0.33.1's amount union shape).
    # @return [Hash] Transfer response
    def usd_class_transfer(amount:, to_perp:, sub_account: nil)
      nonce = timestamp_ms
      amount_str = amount.to_s
      amount_str = "#{amount_str} subaccount:#{sub_account}" if sub_account
      action = {
        type: 'usdClassTransfer',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        amount: amount_str,
        toPerp: to_perp,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { amount: amount_str, toPerp: to_perp, nonce: nonce },
        'HyperliquidTransaction:UsdClassTransfer',
        Signing::EIP712::USD_CLASS_TRANSFER_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Withdraw USDC via the bridge
    # @param amount [String, Numeric] Amount to withdraw
    # @param destination [String] Destination wallet address
    # @return [Hash] Withdrawal response
    def withdraw_from_bridge(amount:, destination:)
      nonce = timestamp_ms
      action = {
        type: 'withdraw3',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        destination: destination,
        amount: amount.to_s,
        time: nonce
      }
      signature = @signer.sign_user_signed_action(
        { destination: destination, amount: amount.to_s, time: nonce },
        'HyperliquidTransaction:Withdraw',
        Signing::EIP712::WITHDRAW_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Move assets between DEX instances
    # @param destination [String] Destination wallet address
    # @param source_dex [String] Source DEX identifier
    # @param destination_dex [String] Destination DEX identifier
    # @param token [String] Token identifier
    # @param amount [String, Numeric] Amount to send
    # @return [Hash] Transfer response
    def send_asset(destination:, source_dex:, destination_dex:, token:, amount:)
      nonce = timestamp_ms
      action = {
        type: 'sendAsset',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        destination: destination,
        sourceDex: source_dex,
        destinationDex: destination_dex,
        token: token,
        amount: amount.to_s,
        fromSubAccount: '',
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        {
          destination: destination, sourceDex: source_dex, destinationDex: destination_dex,
          token: token, amount: amount.to_s, fromSubAccount: '', nonce: nonce
        },
        'HyperliquidTransaction:SendAsset',
        Signing::EIP712::SEND_ASSET_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Create a sub-account
    # @param name [String] Sub-account name
    # @return [Hash] Creation response
    def create_sub_account(name:)
      nonce = timestamp_ms
      action = { type: 'createSubAccount', name: name }
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    # Transfer USDC to/from a sub-account
    # @param sub_account_user [String] Sub-account wallet address
    # @param is_deposit [Boolean] True to deposit into sub-account, false to withdraw
    # @param usd [Numeric] Amount in USD
    # @return [Hash] Transfer response
    def sub_account_transfer(sub_account_user:, is_deposit:, usd:)
      nonce = timestamp_ms
      action = {
        type: 'subAccountTransfer',
        subAccountUser: sub_account_user,
        isDeposit: is_deposit,
        usd: float_to_usd_int(usd)
      }
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    # Transfer spot tokens to/from a sub-account
    # @param sub_account_user [String] Sub-account wallet address
    # @param is_deposit [Boolean] True to deposit into sub-account, false to withdraw
    # @param token [String] Token identifier
    # @param amount [String, Numeric] Amount to transfer
    # @return [Hash] Transfer response
    def sub_account_spot_transfer(sub_account_user:, is_deposit:, token:, amount:)
      nonce = timestamp_ms
      action = {
        type: 'subAccountSpotTransfer',
        subAccountUser: sub_account_user,
        isDeposit: is_deposit,
        token: token,
        amount: amount.to_s
      }
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    # Deposit or withdraw USDC to/from a vault
    # @param vault_address [String] Vault wallet address
    # @param is_deposit [Boolean] True to deposit, false to withdraw
    # @param usd [Numeric] Amount in USD
    # @return [Hash] Vault transfer response
    def vault_transfer(vault_address:, is_deposit:, usd:)
      nonce = timestamp_ms
      action = {
        type: 'vaultTransfer',
        vaultAddress: vault_address,
        isDeposit: is_deposit,
        usd: float_to_usd_int(usd)
      }
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    # Set referral code
    # @param code [String] Referral code
    # @return [Hash] Set referrer response
    def set_referrer(code:)
      nonce = timestamp_ms
      action = { type: 'setReferrer', code: code }
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    # Authorize an agent wallet to trade on behalf of this account
    # @param agent_address [String] Agent's Ethereum address
    # @param agent_name [String, nil] Optional agent name (omitted from action if nil)
    # @return [Hash] Approve agent response
    def approve_agent(agent_address:, agent_name: nil)
      nonce = timestamp_ms
      action = {
        type: 'approveAgent',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        agentAddress: agent_address,
        nonce: nonce
      }
      # agentName is always included in the signed message (empty string if nil),
      # but only included in the posted action if a name was provided (matches Python SDK)
      action[:agentName] = agent_name if agent_name
      signature = @signer.sign_user_signed_action(
        { agentAddress: agent_address, agentName: agent_name || '', nonce: nonce },
        'HyperliquidTransaction:ApproveAgent',
        Signing::EIP712::APPROVE_AGENT_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Approve a builder fee rate for a builder address
    # Users must approve a builder before orders with that builder can be placed.
    # @param builder [String] Builder's Ethereum address
    # @param max_fee_rate [String] Maximum fee rate (e.g., "0.01%" for 1 basis point)
    # @return [Hash] Approve builder fee response
    def approve_builder_fee(builder:, max_fee_rate:)
      nonce = timestamp_ms
      action = {
        type: 'approveBuilderFee',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        maxFeeRate: max_fee_rate,
        builder: builder,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { maxFeeRate: max_fee_rate, builder: builder, nonce: nonce },
        'HyperliquidTransaction:ApproveBuilderFee',
        Signing::EIP712::APPROVE_BUILDER_FEE_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Delegate or undelegate HYPE tokens to a validator
    # @param validator [String] Validator's Ethereum address
    # @param wei [Integer] Amount as float * 1e8 (e.g., 1 HYPE = 100_000_000)
    # @param is_undelegate [Boolean] True to undelegate, false to delegate
    # @return [Hash] Token delegate response
    def token_delegate(validator:, wei:, is_undelegate:)
      nonce = timestamp_ms
      action = {
        type: 'tokenDelegate',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        validator: validator,
        wei: wei,
        isUndelegate: is_undelegate,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { validator: validator, wei: wei, isUndelegate: is_undelegate, nonce: nonce },
        'HyperliquidTransaction:TokenDelegate',
        Signing::EIP712::TOKEN_DELEGATE_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Enable or disable HIP-3 DEX abstraction for automatic collateral transfers
    # When enabled, collateral is automatically transferred to HIP-3 dexes when trading
    # @param enabled [Boolean] True to enable, false to disable DEX abstraction
    # @param user [String, nil] User address (defaults to signer address)
    # @return [Hash] User DEX abstraction response
    def user_dex_abstraction(enabled:, user: nil)
      nonce = timestamp_ms
      user_address = user || @signer.address
      action = {
        type: 'userDexAbstraction',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        user: user_address,
        enabled: enabled,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { user: user_address, enabled: enabled, nonce: nonce },
        'HyperliquidTransaction:UserDexAbstraction',
        Signing::EIP712::USER_DEX_ABSTRACTION_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Enable HIP-3 DEX abstraction via agent (L1 action, enable only)
    # This allows agents to enable DEX abstraction for the account they're trading on behalf of
    # @param vault_address [String, nil] Vault address if trading on behalf of a vault
    # @return [Hash] Agent enable DEX abstraction response
    def agent_enable_dex_abstraction(vault_address: nil)
      nonce = timestamp_ms
      action = { type: 'agentEnableDexAbstraction' }
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Set the agent abstraction mode (L1 action `agentSetAbstraction`).
    # @param abstraction [String] One of 'u' (unified), 'p' (portfolio margin), 'i' (isolated/disabled)
    # @param vault_address [String, nil] Vault address if acting on behalf of a vault
    # @return [Hash] Exchange response
    def agent_set_abstraction(abstraction:, vault_address: nil)
      nonce = timestamp_ms
      action = { type: 'agentSetAbstraction', abstraction: abstraction }
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Set the abstraction mode for a user (`userSetAbstraction` user-signed action).
    # The `user` address is lowercased to match the Python SDK and protocol expectations.
    # @param user [String] Wallet address whose abstraction is being set
    # @param abstraction [String] One of 'unifiedAccount', 'portfolioMargin', 'disabled'
    #   (long form; the L1 agentSetAbstraction uses 'u'/'p'/'i')
    # @return [Hash] Exchange response
    def user_set_abstraction(user:, abstraction:)
      nonce = timestamp_ms
      user_lower = user.downcase
      action = {
        type: 'userSetAbstraction',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        user: user_lower,
        abstraction: abstraction,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { user: user_lower, abstraction: abstraction, nonce: nonce },
        'HyperliquidTransaction:UserSetAbstraction',
        Signing::EIP712::USER_SET_ABSTRACTION_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Update the global expiration timestamp applied to subsequent L1 actions.
    # `expires_after` is not supported on user-signed actions (e.g. `usd_send`,
    # `withdraw_from_bridge`) and must be nil for those calls to succeed.
    # @param value [Integer, nil] Unix timestamp in milliseconds, or nil to clear
    attr_writer :expires_after

    # Toggle EVM big-blocks mode for this account (`evmUserModify` L1 action).
    # When enabled, EVM transactions from this account are routed to big blocks.
    # @param enable [Boolean] True to enable big blocks, false to disable
    # @return [Hash] Exchange response
    def use_big_blocks(enable:)
      nonce = timestamp_ms
      action = { type: 'evmUserModify', usingBigBlocks: enable }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # No-op L1 action — useful for burning a specific nonce slot without side effects.
    # @param nonce [Integer, nil] Nonce to consume (defaults to current timestamp_ms)
    # @param vault_address [String, nil] Vault address if acting on behalf of a vault
    # @return [Hash] Exchange response
    def noop(nonce: nil, vault_address: nil)
      nonce ||= timestamp_ms
      action = { type: 'noop' }
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Submit a priority-bid gossip message (L1 action `gossipPriorityBid`).
    # Used by validators / priority bidders to gossip a bid for a given slot.
    # @param slot_id [Integer] Slot identifier the bid applies to
    # @param ip [String] Bidder IP address (string form expected by the protocol)
    # @param max_gas [Integer] Maximum gas the bidder is willing to pay
    # @param vault_address [String, nil] Vault address if acting on behalf of a vault
    # @return [Hash] Exchange response
    def gossip_priority_bid(slot_id:, ip:, max_gas:, vault_address: nil)
      nonce = timestamp_ms
      action = { type: 'gossipPriorityBid', slotId: slot_id, ip: ip, maxGas: max_gas }
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Convert this account into a multi-sig user (`convertToMultiSigUser` user-signed action).
    # The set of authorized signers and the threshold are JSON-encoded into the action's
    # `signers` field as required by the Hyperliquid protocol.
    # @param authorized_users [Array<String>] Authorized signer addresses; sorted before signing
    # @param threshold [Integer] Number of signatures required to authorize an action
    # @return [Hash] Exchange response
    def convert_to_multi_sig_user(authorized_users:, threshold:)
      nonce = timestamp_ms
      sorted_users = authorized_users.sort
      signers_json = JSON.generate({ authorizedUsers: sorted_users, threshold: threshold })
      action = {
        type: 'convertToMultiSigUser',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        signers: signers_json,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { signers: signers_json, nonce: nonce },
        'HyperliquidTransaction:ConvertToMultiSigUser',
        Signing::EIP712::CONVERT_TO_MULTI_SIG_USER_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Submit a multi-signature action wrapping any inner exchange action with N pre-collected
    # co-signer signatures (`multiSig` user-signed envelope). The submitter's outer signature
    # authorises execution; co-signer signatures must be collected externally via
    # `Signing::MultiSig.sign_as_co_signer_l1` (for L1 inner actions) or
    # `Signing::MultiSig.sign_as_co_signer_user_signed` (for user-signed inner actions).
    # @param multi_sig_user [String] Address of the multi-sig user being acted on
    # @param inner_action [Hash] The wrapped action body
    # @param signatures [Array<Hash>] Co-signer signatures (each :r, :s, :v)
    # @param nonce [Integer, nil] Nonce timestamp; defaults to `timestamp_ms`. Must match the
    #   nonce used by every co-signer when they signed.
    # @param vault_address [String, nil] Optional vault address (must match co-signer hashes)
    # @return [Hash] Exchange response
    def multi_sig(multi_sig_user:, inner_action:, signatures:, nonce: nil, vault_address: nil)
      nonce ||= timestamp_ms
      envelope = Signing::MultiSig.build_envelope(
        inner_action: inner_action,
        multi_sig_user: multi_sig_user,
        outer_signer: @signer.address,
        signatures: signatures
      )
      multi_sig_action_hash = Signing::MultiSig.envelope_action_hash(
        envelope: envelope,
        nonce: nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      signature = @signer.sign_user_signed_action(
        { multiSigActionHash: multi_sig_action_hash, nonce: nonce },
        Signing::MultiSig::OUTER_PRIMARY_TYPE,
        Signing::EIP712::MULTI_SIG_TYPES
      )
      post_action(envelope, signature, nonce, vault_address)
    end

    # Claim accrued referral-program rewards (`claimRewards` L1 action).
    # @return [Hash] Exchange response
    def claim_rewards
      nonce = timestamp_ms
      action = { type: 'claimRewards' }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Set the leaderboard display name (`setDisplayName` L1 action).
    # Pass an empty string to remove the existing display name.
    # @param display_name [String] Display name (max 20 characters)
    # @return [Hash] Exchange response
    def set_display_name(display_name:)
      nonce = timestamp_ms
      action = { type: 'setDisplayName', displayName: display_name }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Register a new referral code for this account (`registerReferrer` L1 action).
    # Distinct from `set_referrer`, which records a referrer the account was referred *by*.
    # @param code [String] Referral code to create (1–20 characters)
    # @return [Hash] Exchange response
    def register_referrer(code:)
      nonce = timestamp_ms
      action = { type: 'registerReferrer', code: code }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Top up isolated margin to target a specific leverage (`topUpIsolatedOnlyMargin` L1 action).
    # @param coin [String] Asset symbol (perps only)
    # @param leverage [String, Numeric] Target leverage (sent as float string per protocol)
    # @param vault_address [String, nil] Vault address if acting on behalf of a vault
    # @return [Hash] Exchange response
    def top_up_isolated_only_margin(coin:, leverage:, vault_address: nil)
      nonce = timestamp_ms
      action = {
        type: 'topUpIsolatedOnlyMargin',
        asset: asset_index(coin),
        leverage: leverage.to_s
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Modify a vault's configuration (`vaultModify` L1 action).
    # Only the vault leader may submit this. Either flag may be omitted (sent as null).
    # @param vault_address [String] Vault address being modified
    # @param allow_deposits [Boolean, nil] Allow follower deposits (nil = unchanged)
    # @param always_close_on_withdraw [Boolean, nil] Always close positions on withdrawal (nil = unchanged)
    # @return [Hash] Exchange response
    def vault_modify(vault_address:, allow_deposits: nil, always_close_on_withdraw: nil)
      nonce = timestamp_ms
      action = {
        type: 'vaultModify',
        vaultAddress: vault_address,
        allowDeposits: allow_deposits,
        alwaysCloseOnWithdraw: always_close_on_withdraw
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Distribute funds from a vault to followers (`vaultDistribute` L1 action).
    # Only the vault leader may submit this. Pass `usd: 0` to close the vault.
    # @param vault_address [String] Vault address
    # @param usd [Numeric] USD amount to distribute (scaled to integer cents-of-cents internally)
    # @return [Hash] Exchange response
    def vault_distribute(vault_address:, usd:)
      nonce = timestamp_ms
      action = {
        type: 'vaultDistribute',
        vaultAddress: vault_address,
        usd: float_to_usd_int(usd)
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Create a new vault with the calling wallet as leader (`createVault` L1 action).
    # @param name [String] Vault name (server-enforced 3–50 characters)
    # @param description [String] Vault description (server-enforced 10–250 characters)
    # @param initial_usd [Numeric] Initial USD seed (server-enforced $100 minimum);
    #   scaled internally to integer 1e6 micro-USD

    # @return [Hash] Exchange response — on success `response.data` is the new vault address
    def create_vault(name:, description:, initial_usd:)
      nonce = timestamp_ms
      action = {
        type: 'createVault',
        name: name,
        description: description,
        initialUsd: float_to_usd_int(initial_usd),
        nonce: nonce
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Borrow, lend, supply, or withdraw HIP-2 borrow/lend assets (`borrowLend` L1 action).
    # Companion to the four HIP-2 info methods (`borrow_lend_user_state` etc.).
    # @param operation [String] One of 'supply', 'withdraw', 'repay', 'borrow'
    # @param token [Integer] HIP-2 token ID (e.g. 0 for USDC)
    # @param amount [String, Numeric, nil] Amount to operate on; pass nil to use the full position
    # @param vault_address [String, nil] Vault address if acting on behalf of a vault
    # @return [Hash] Exchange response
    def borrow_lend(operation:, token:, amount: nil, vault_address: nil)
      nonce = timestamp_ms
      action = {
        type: 'borrowLend',
        operation: operation,
        token: token,
        amount: amount&.to_s
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Rename a sub-account (`subAccountModify` L1 action).
    # @param sub_account_user [String] Sub-account wallet address to rename
    # @param name [String] New sub-account name (1–16 characters)
    # @return [Hash] Exchange response
    def sub_account_modify(sub_account_user:, name:)
      nonce = timestamp_ms
      action = {
        type: 'subAccountModify',
        subAccountUser: sub_account_user,
        name: name
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Link a staking account to a trading account for fee-discount attribution
    # (`linkStakingUser` user-signed action).
    # The trading user initiates with `is_finalize: false`; the staking user finalizes
    # the permanent link with `is_finalize: true`. The `user` field is the *other*
    # account address in each direction.
    # @param user [String] The counterpart account address (staking address when initiating, trading when finalizing)
    # @param is_finalize [Boolean] False = trading user initiates, true = staking user finalizes
    # @return [Hash] Exchange response
    def link_staking_user(user:, is_finalize:)
      nonce = timestamp_ms
      action = {
        type: 'linkStakingUser',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        user: user,
        isFinalize: is_finalize,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { user: user, isFinalize: is_finalize, nonce: nonce },
        'HyperliquidTransaction:LinkStakingUser',
        Signing::EIP712::LINK_STAKING_USER_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Permanently disable a linked trading user, locking its funds
    # (`stakingLinkDisableTradingUser` user-signed action). Sent by the staking user.
    # After 1 year of locking, funds from the trading user are automatically transferred
    # to the staking user. **This action is irreversible.** The `trading_user` address is
    # lowercased to match the address-field convention used by other user-signed actions.
    # @param trading_user [String] Trading user address to disable
    # @return [Hash] Exchange response
    def staking_link_disable_trading_user(trading_user:)
      nonce = timestamp_ms
      trading_user_lower = trading_user.downcase
      action = {
        type: 'stakingLinkDisableTradingUser',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        tradingUser: trading_user_lower,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { tradingUser: trading_user_lower, nonce: nonce },
        'HyperliquidTransaction:StakingLinkDisableTradingUser',
        Signing::EIP712::STAKING_LINK_DISABLE_TRADING_USER_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Move assets between DEX instances on behalf of an agent's principal
    # (`agentSendAsset` L1 action). Unlike `send_asset` (which is user-signed),
    # this is signed by an agent and the destination must equal the agent's
    # principal address. `source_dex`/`destination_dex` accept "" (default USDC
    # perp DEX) and "spot" (spot trading) per protocol convention.
    # @param destination [String] Destination wallet address (must match the agent's principal)
    # @param source_dex [String] Source DEX identifier
    # @param destination_dex [String] Destination DEX identifier
    # @param token [String] Token in "tokenName:tokenId" format
    # @param amount [String, Numeric] Amount to send
    # @param from_sub_account [String] Source sub-account address, or empty string for the principal
    # @return [Hash] Exchange response
    def agent_send_asset(destination:, source_dex:, destination_dex:, token:, amount:,
                         from_sub_account: '')
      nonce = timestamp_ms
      action = {
        type: 'agentSendAsset',
        destination: destination,
        sourceDex: source_dex,
        destinationDex: destination_dex,
        token: token,
        amount: amount.to_s,
        fromSubAccount: from_sub_account,
        nonce: nonce
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Deposit to or withdraw from an HIP-3 DEX's backstop liquidator
    # (`hip3LiquidatorTransfer` L1 action). `ntl` is denominated in 1e-6 quote
    # tokens and the protocol requires it to be a multiple of 1_000_000_000
    # (i.e. $1,000 increments).
    # @param dex [String] HIP-3 DEX identifier
    # @param ntl [Integer] Notional amount in 1e-6 quote tokens (multiple of 1_000_000_000)
    # @param is_deposit [Boolean] True to deposit into the backstop, false to withdraw
    # @return [Hash] Exchange response
    def hip3_liquidator_transfer(dex:, ntl:, is_deposit:)
      nonce = timestamp_ms
      action = { type: 'hip3LiquidatorTransfer', dex: dex, ntl: ntl, isDeposit: is_deposit }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Transfer an asset from Core to HyperEVM with an arbitrary calldata payload
    # (`sendToEvmWithData` user-signed action). Intended for `ICoreReceiveWithData`
    # contracts that react atomically to the deposit. `data` accepts a hex string
    # ('0x' or '0x...'); the EIP-712 signer hashes it as `bytes`.
    # `destination_recipient` is NOT lowercased — `address_encoding` may be
    # 'base58' for non-EVM target chains, where lowercasing would corrupt the value.
    # @param token [String] Token symbol (e.g. "USDC")
    # @param amount [String, Numeric] Amount as UnsignedDecimal (NOT wei); coerced via to_s
    # @param source_dex [String] Source DEX identifier (e.g. "spot")
    # @param destination_recipient [String] Recipient address on the destination chain (hex or base58)
    # @param address_encoding [String] One of 'hex' or 'base58'
    # @param destination_chain_id [Integer] Target EVM chain id (e.g. 998 for HyperEVM testnet)
    # @param gas_limit [Integer] Gas limit for the destination EVM call
    # @param data [String] ABI calldata hex string ('0x' for empty payload)
    # @return [Hash] Exchange response
    def send_to_evm_with_data(token:, amount:, source_dex:, destination_recipient:,
                              address_encoding:, destination_chain_id:, gas_limit:, data: '0x')
      nonce = timestamp_ms
      action = {
        type: 'sendToEvmWithData',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        token: token,
        amount: amount.to_s,
        sourceDex: source_dex,
        destinationRecipient: destination_recipient,
        addressEncoding: address_encoding,
        destinationChainId: destination_chain_id.to_i,
        gasLimit: gas_limit.to_i,
        data: data,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { token: token, amount: amount.to_s, sourceDex: source_dex,
          destinationRecipient: destination_recipient, addressEncoding: address_encoding,
          destinationChainId: destination_chain_id.to_i, gasLimit: gas_limit.to_i,
          data: data, nonce: nonce },
        'HyperliquidTransaction:SendToEvmWithData',
        Signing::EIP712::SEND_TO_EVM_WITH_DATA_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Toggle cross-portfolio-margin mode for a user (`userPortfolioMargin` user-signed action).
    # The `user` address is lowercased to match the Python SDK and protocol expectations.
    # @param user [String] Wallet address whose portfolio-margin mode is being toggled
    # @param enabled [Boolean] True to enable cross-portfolio margin, false to disable
    # @return [Hash] Exchange response
    def user_portfolio_margin(user:, enabled:)
      nonce = timestamp_ms
      user_lower = user.downcase
      action = {
        type: 'userPortfolioMargin',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        user: user_lower,
        enabled: enabled,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { user: user_lower, enabled: enabled, nonce: nonce },
        'HyperliquidTransaction:UserPortfolioMargin',
        Signing::EIP712::USER_PORTFOLIO_MARGIN_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Deposit native HYPE from the user's spot account into staking (`cDeposit` user-signed action).
    # @param wei [Integer] Amount of wei to deposit into staking (float * 1e8)
    # @return [Hash] Exchange response
    def c_deposit(wei:)
      nonce = timestamp_ms
      wei_int = wei.to_i
      action = {
        type: 'cDeposit',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        wei: wei_int,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { wei: wei_int, nonce: nonce },
        'HyperliquidTransaction:CDeposit',
        Signing::EIP712::C_DEPOSIT_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Deposit native HYPE from the user's spot account into staking (`cDeposit2` L1 action). Same
    # effect as `c_deposit`, but L1-signed, so an agent (API) wallet can sign it. Supports expires_after.
    # @param wei [Integer] Amount of wei to deposit into staking (float * 1e8)
    # @return [Hash] Exchange response
    def c_deposit2(wei:)
      nonce = timestamp_ms
      action = { type: 'cDeposit2', wei: wei.to_i }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Withdraw native HYPE from staking back into the user's spot account (`cWithdraw` user-signed action).
    # @param wei [Integer] Amount of wei to withdraw from staking (float * 1e8)
    # @return [Hash] Exchange response
    def c_withdraw(wei:)
      nonce = timestamp_ms
      wei_int = wei.to_i
      action = {
        type: 'cWithdraw',
        signatureChainId: '0x66eee',
        hyperliquidChain: Signing::EIP712.hyperliquid_chain(testnet: @testnet),
        wei: wei_int,
        nonce: nonce
      }
      signature = @signer.sign_user_signed_action(
        { wei: wei_int, nonce: nonce },
        'HyperliquidTransaction:CWithdraw',
        Signing::EIP712::C_WITHDRAW_TYPES
      )
      post_action(action, signature, nonce, nil)
    end

    # Place a TWAP order (`twapOrder` L1 action). The order is sliced over `minutes`
    # minutes (5..1440). When `randomize` is true the protocol randomizes the timing
    # of individual child orders. `size` is denominated in base currency units.
    # @param coin [String] Asset symbol
    # @param is_buy [Boolean] True for buy/long, false for sell/short
    # @param size [String, Numeric] Total order size (base currency units)
    # @param reduce_only [Boolean] Reduce-only flag
    # @param minutes [Integer] TWAP duration in minutes (5..1440)
    # @param randomize [Boolean] Randomize order timing
    # @param vault_address [String, nil] Vault address if acting on behalf of a vault
    # @param details [Hash, nil] Optional trigger/stop price config: { t: { p:, a: } | nil, s: <UnsignedDecimal> | nil }
    # @return [Hash] Exchange response — on success `response.data.status.running.twapId`
    def twap_order(coin:, is_buy:, size:, reduce_only:, minutes:, randomize:, vault_address: nil, details: nil)
      nonce = timestamp_ms
      action = {
        type: 'twapOrder',
        twap: {
          a: asset_index(coin),
          b: is_buy,
          s: float_to_wire(size),
          r: reduce_only,
          m: minutes,
          t: randomize
        }
      }
      action[:details] = details unless details.nil?
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Cancel a TWAP order by id (`twapCancel` L1 action).
    # @param coin [String] Asset symbol the TWAP applies to
    # @param twap_id [Integer] TWAP id returned by `twap_order`
    # @param vault_address [String, nil] Vault address if acting on behalf of a vault
    # @return [Hash] Exchange response
    def twap_cancel(coin:, twap_id:, vault_address: nil)
      nonce = timestamp_ms
      action = { type: 'twapCancel', a: asset_index(coin), t: twap_id }
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Place a trailing stop order (`trailingStop` L1 action).
    # @param coin [String] Asset symbol
    # @param is_buy [Boolean] True for buy/long, false for sell/short
    # @param size [String, Numeric] Order size (base currency units)
    # @param reduce_only [Boolean] Reduce-only flag
    # @param retracement [Hash] Trailing retracement config, passed through verbatim:
    #   { pct: "<percent String, e.g. '1.234%'>" } or { px: "<price String>" }
    # @param activation_px [String, nil] Activation price; nil sends null (no activation threshold)
    # @param vault_address [String, nil] Vault address if acting on behalf of a vault
    # @return [Hash] Exchange response — on success `response.data.oid`
    def trailing_stop(coin:, is_buy:, size:, reduce_only:, retracement:, activation_px: nil, vault_address: nil)
      nonce = timestamp_ms
      action = {
        type: 'trailingStop',
        asset: asset_index(coin),
        isBuy: is_buy,
        sz: float_to_wire(size),
        reduceOnly: reduce_only,
        retracement: retracement,
        activationPx: activation_px
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        vault_address: vault_address,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, vault_address)
    end

    # Reserve additional rate-limited actions for a fee (`reserveRequestWeight` L1 action).
    # @param weight [Integer] Amount of request weight to reserve
    # @param destination [String, nil] Address of an existing user to reserve the weight for; nil omits the field
    # @return [Hash] Exchange response
    def reserve_request_weight(weight:, destination: nil)
      nonce = timestamp_ms
      action = { type: 'reserveRequestWeight', weight: weight }
      action[:destination] = destination unless destination.nil?
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # HIP-4: split `amount` quote tokens into `amount` Yes and `amount` No shares
    # of an outcome (`userOutcome` L1 action, splitOutcome variant).
    # @param outcome [Integer] Outcome identifier
    # @param amount [String, Numeric] Amount of quote tokens to split (UnsignedDecimal, coerced via to_s)
    # @return [Hash] Exchange response
    def split_outcome(outcome:, amount:)
      nonce = timestamp_ms
      action = {
        type: 'userOutcome',
        splitOutcome: { outcome: outcome, amount: amount.to_s }
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # HIP-4: merge `amount` Yes and `amount` No shares of an outcome back into
    # `amount` quote tokens (`userOutcome` L1 action, mergeOutcome variant).
    # Pass `amount: nil` to merge the maximum available.
    # @param outcome [Integer] Outcome identifier
    # @param amount [String, Numeric, nil] Amount of shares to merge; nil = maximum available
    # @return [Hash] Exchange response
    def merge_outcome(outcome:, amount: nil)
      nonce = timestamp_ms
      action = {
        type: 'userOutcome',
        mergeOutcome: { outcome: outcome, amount: amount&.to_s }
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # HIP-4: merge `amount` Yes shares from every outcome of a question into
    # `amount` quote tokens (`userOutcome` L1 action, mergeQuestion variant).
    # Pass `amount: nil` to merge the maximum available.
    # @param question [Integer] Question identifier
    # @param amount [String, Numeric, nil] Amount of shares to merge; nil = maximum available
    # @return [Hash] Exchange response
    def merge_question(question:, amount: nil)
      nonce = timestamp_ms
      action = {
        type: 'userOutcome',
        mergeQuestion: { question: question, amount: amount&.to_s }
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # HIP-4: convert `amount` No shares from one outcome of a question into
    # `amount` Yes shares of every other outcome associated with that question
    # (`userOutcome` L1 action, negateOutcome variant).
    # @param question [Integer] Question identifier
    # @param outcome [Integer] Outcome identifier whose No shares are being negated
    # @param amount [String, Numeric] Amount of No shares to negate (UnsignedDecimal, coerced via to_s)
    # @return [Hash] Exchange response
    def negate_outcome(question:, outcome:, amount:)
      nonce = timestamp_ms
      action = {
        type: 'userOutcome',
        negateOutcome: { question: question, outcome: outcome, amount: amount.to_s }
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Activate the signer as a HIP-4 outcome deployer and claim a venue name
    # (`activateOutcomeDeployer` L1 action, activate variant). Irreversible in practice:
    # the stake is locked for the minimum staking duration and the venue name stays
    # reserved forever. Requires Standard account abstraction ("disabled").
    # @param venue_name [String] Venue to claim (2-4 lowercase ASCII letters; server-validated)
    # @return [Hash] Exchange response
    def activate_outcome_deployer(venue_name:)
      outcome_deployer_activation({ activate: { venueName: venue_name } })
    end

    # Permanently deactivate the signer as a HIP-4 outcome deployer
    # (`activateOutcomeDeployer` L1 action, deactivate variant). Requires the minimum
    # staking duration to have elapsed and no active outcomes; the account can never
    # activate again and its venue name stays reserved.
    # @return [Hash] Exchange response
    def deactivate_outcome_deployer
      outcome_deployer_activation({ deactivate: nil })
    end

    # HIP-4: deploy a standalone YES/NO outcome from a standalone-outcome template
    # (`outcomeDeploy` L1 action, registerStandaloneOutcomeFromTemplate operation).
    # The response is passed through unmodified; callers must check its `status`.
    # @param venue [String] Deployer venue (sub-deployers pass the venue they act for)
    # @param template_id [String] Template id (see Info#outcome_templates)
    # @param keyword_to_value [Hash, Array<Array(String, String)>] One value per template
    #   keyword; keys/values are stringified and sorted by keyword before signing
    # @param deployer_fee_scale [String, Numeric] Decimal in [0, 10]; Strings are sent verbatim
    # @return [Hash] Exchange response
    def register_standalone_outcome_from_template(venue:, template_id:, keyword_to_value:, deployer_fee_scale:)
      instance = outcome_template_instance(template_id, keyword_to_value, deployer_fee_scale)
      outcome_deploy_action(venue, { registerStandaloneOutcomeFromTemplate: instance })
    end

    # HIP-4: deploy a question plus its named outcomes in one action
    # (`outcomeDeploy` L1 action, registerQuestionFromTemplate operation). The protocol
    # also creates the question's fallback outcome.
    # @param venue [String] Deployer venue
    # @param template_id [String] Question template id
    # @param keyword_to_value [Hash, Array] Question template keyword values (sorted by the SDK)
    # @param deployer_fee_scale [String, Numeric] Decimal in [0, 10], applies to every outcome of the question
    # @param named_outcomes [Array<Hash>] Each `{ template_id:, keyword_to_value: }`; order preserved
    # @return [Hash] Exchange response
    def register_question_from_template(venue:, template_id:, keyword_to_value:, deployer_fee_scale:, named_outcomes:)
      outcome_deploy_action(
        venue,
        { registerQuestionFromTemplate: {
          questionTemplateInstance: outcome_template_instance(template_id, keyword_to_value, deployer_fee_scale),
          namedOutcomeTemplateInstances: named_outcomes.map do |named|
            outcome_template_instance(named.fetch(:template_id), named.fetch(:keyword_to_value))
          end
        } }
      )
    end

    # HIP-4: add one named outcome to a live template-deployed question
    # (`outcomeDeploy` L1 action, registerAndAssociateNamedOutcomeFromTemplate operation).
    # @param venue [String] Deployer venue
    # @param question [Integer] Question identifier
    # @param template_id [String] Question-outcome template id (parent must be the question's template)
    # @param keyword_to_value [Hash, Array] Template keyword values (sorted by the SDK)
    # @return [Hash] Exchange response
    def register_and_associate_named_outcome_from_template(venue:, question:, template_id:, keyword_to_value:)
      outcome_deploy_action(
        venue,
        { registerAndAssociateNamedOutcomeFromTemplate: {
          question: question.to_i,
          namedOutcomeTemplateInstance: outcome_template_instance(template_id, keyword_to_value)
        } }
      )
    end

    # HIP-4: settle one outcome of the venue (`outcomeDeploy` L1 action, settleOutcome operation).
    # `name`, `description` and `side_names` must exactly match the outcome (copy them from
    # Info#outcome_meta: name, description, sideSpecs[].name).
    # @param venue [String] Deployer venue
    # @param outcome [Integer] Outcome identifier
    # @param settle_fraction [String, Numeric] Payout fraction of the first side in [0, 1]
    # @param name [String] Outcome name
    # @param description [String] Outcome description
    # @param side_names [Array<String>] The two side names
    # @param details [String] Settlement details (protocol currently requires '')
    # @return [Hash] Exchange response
    def settle_outcome(venue:, outcome:, settle_fraction:, name:, description:, side_names:, details: '')
      settlement = outcome_settlement(outcome: outcome, settle_fraction: settle_fraction, name: name,
                                      description: description, side_names: side_names, details: details)
      outcome_deploy_action(venue, { settleOutcome: settlement })
    end

    # HIP-4: settle all remaining named outcomes of a question in one action
    # (`outcomeDeploy` L1 action, settleQuestion2 operation; the original settleQuestion
    # is discontinued). Exactly one settlement must use fraction "1", the rest "0".
    # @param venue [String] Deployer venue
    # @param question [Integer] Question identifier
    # @param name [String] Question name (must match outcome_meta)
    # @param description [String] Question description (must match outcome_meta)
    # @param settlements [Array<Hash>] Each `{ outcome:, settle_fraction:, name:, description:,
    #   side_names:, details: '' }` with Symbol keys; order preserved
    # @return [Hash] Exchange response
    def settle_question(venue:, question:, name:, description:, settlements:)
      outcome_deploy_action(
        venue,
        { settleQuestion2: {
          question: question.to_i,
          outcomeSettlements: settlements.map { |s| outcome_settlement(**s) },
          nameAndDescription: [name, description]
        } }
      )
    end

    # HIP-4: grant or revoke sub-deployer permissions per operation
    # (`outcomeDeploy` L1 action, setSubDeployers operation).
    # @param venue [String] Deployer venue
    # @param changes [Array<Hash>] Each `{ variant:, user:, allowed: }` where variant is the camelCase
    #   wire name (registerStandaloneOutcomeFromTemplate, registerQuestionFromTemplate,
    #   registerAndAssociateNamedOutcomeFromTemplate, settleOutcome, or settleQuestion — which
    #   authorizes settle_question); user is lowercased; order preserved
    # @return [Hash] Exchange response
    def set_outcome_sub_deployers(venue:, changes:)
      outcome_deploy_action(
        venue,
        { setSubDeployers: changes.map do |change|
          { variant: change.fetch(:variant).to_s, user: change.fetch(:user).downcase, allowed: change.fetch(:allowed) }
        end }
      )
    end

    # Finalize the link between a HyperCore spot token and an ERC-20 contract on
    # HyperEVM (`finalizeEvmContract` L1 action). `input` selects the verification method
    # and is passed through verbatim — accepts a Hash `{ create: { nonce: <int> } }` for an
    # EOA-deployed contract, or one of the strings `"firstStorageSlot"` / `"customStorageSlot"`
    # for contracts that store the finalizer address in a known storage slot.
    # @param token [Integer] HyperCore spot token identifier to link
    # @param input [Hash, String] Verification method (see above)
    # @return [Hash] Exchange response
    def finalize_evm_contract(token:, input:)
      nonce = timestamp_ms
      action = {
        type: 'finalizeEvmContract',
        token: token,
        input: input
      }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Opt in or out of spot dusting (`spotUser` L1 action).
    # Spot dusting is the protocol's automatic conversion of small spot balances.
    # Despite the generic action name, this method exclusively toggles that opt-out flag.
    # @param opt_out [Boolean] True to opt out of spot dusting, false to opt in
    # @return [Hash] Exchange response
    def spot_user(opt_out:)
      nonce = timestamp_ms
      action = { type: 'spotUser', toggleSpotDusting: { optOut: opt_out } }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Authorize an AQAv2 role (`authorizeAqav2Role` L1 action).
    # @param token [Integer] Token identifier
    # @param role [String] Role to authorize ("technical" or "treasury")
    # @return [Hash] Exchange response
    def authorize_aqav2_role(token:, role:)
      nonce = timestamp_ms
      action = { type: 'authorizeAqav2Role', token: token.to_i, role: role }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Validator operators: jail the signer's own validator (`CSignerAction` L1 action, jailSelf variant).
    # Must be signed by the validator's registered signer key.
    # @return [Hash] Exchange response
    def c_signer_jail_self
      c_signer_action(:jailSelf)
    end

    # Validator operators: unjail the signer's own validator (`CSignerAction` L1 action, unjailSelf variant).
    # Must be signed by the validator's registered signer key.
    # @return [Hash] Exchange response
    def c_signer_unjail_self
      c_signer_action(:unjailSelf)
    end

    # Validator operators: vote on the risk-free rate for the aligned quote asset
    # (`validatorL1Stream` L1 action).
    # @param risk_free_rate [String, Numeric] Rate as a decimal (e.g. "0.04" for 4%); normalised via float_to_wire
    # @return [Hash] Exchange response
    def validator_l1_stream(risk_free_rate:)
      nonce = timestamp_ms
      action = { type: 'validatorL1Stream', riskFreeRate: float_to_wire(risk_free_rate) }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Validator operators: register a new validator (`CValidatorAction` L1 action, register variant).
    # Signed by the validator (owner) key. Wire keys are protocol-literal snake_case.
    # @param node_ip [String] Validator node IP address (sent as { Ip: node_ip })
    # @param name [String] Validator name
    # @param description [String] Validator description
    # @param delegations_disabled [Boolean] Whether delegations are disabled
    # @param commission_bps [Integer] Commission in basis points
    # @param signer [String] Signer address (lowercased)
    # @param unjailed [Boolean] Initial jail status (true = unjailed)
    # @param initial_wei [Integer] Initial self-stake in wei
    # @return [Hash] Exchange response
    def c_validator_register(node_ip:, name:, description:, delegations_disabled:, commission_bps:,
                             signer:, unjailed:, initial_wei:)
      c_validator_action(
        register: {
          profile: {
            node_ip: { Ip: node_ip },
            name: name,
            description: description,
            delegations_disabled: delegations_disabled,
            commission_bps: Integer(commission_bps),
            signer: signer.downcase
          },
          unjailed: unjailed,
          initial_wei: Integer(initial_wei)
        }
      )
    end

    # Validator operators: change the validator profile (`CValidatorAction` L1 action, changeProfile variant).
    # Every field is always sent; nil means "leave unchanged" (sent as JSON null).
    # @param unjailed [Boolean] Desired jail status (required)
    # @param node_ip [String, nil] New node IP (sent as { Ip: node_ip }) or nil
    # @param name [String, nil] New name or nil
    # @param description [String, nil] New description or nil
    # @param disable_delegations [Boolean, nil] Enable/disable delegations, or nil
    # @param commission_bps [Integer, nil] New commission in basis points, or nil
    # @param signer [String, nil] New signer address (lowercased), or nil
    # @return [Hash] Exchange response
    def c_validator_change_profile(unjailed:, node_ip: nil, name: nil, description: nil,
                                   disable_delegations: nil, commission_bps: nil, signer: nil)
      c_validator_action(
        changeProfile: {
          node_ip: node_ip.nil? ? nil : { Ip: node_ip },
          name: name,
          description: description,
          unjailed: unjailed,
          disable_delegations: disable_delegations,
          commission_bps: commission_bps.nil? ? nil : Integer(commission_bps),
          signer: signer&.downcase
        }
      )
    end

    # Validator operators: unregister the validator (`CValidatorAction` L1 action, unregister variant).
    # @return [Hash] Exchange response
    def c_validator_unregister
      c_validator_action(unregister: nil)
    end

    # --- HIP-3 perp deployer actions (perpDeploy L1 action) ---
    # All are L1-signed `perpDeploy` actions; none accept vault_address; expires_after propagates.
    # Coins are full HIP-3 names ("<dex>:<COIN>"). Decimal args accept String (sent verbatim)
    # or Numeric (normalized via float_to_wire). Integer args are Integer()-coerced and never scaled.

    # Register a new asset on a HIP-3 perp dex (legacy `registerAsset` variant, Python SDK parity).
    # Passing `schema:` also creates the dex (first registration). `max_gas: nil` bids the current
    # deploy-auction price; `max_gas: 0` uses a reserve deployment (check perp_deploy_auction_status first).
    # @param dex [String] Perp dex name (2-4 lowercase chars)
    # @param coin [String] Full asset name, e.g. "test:TEST0"
    # @param sz_decimals [Integer] Size decimals
    # @param oracle_px [String, Numeric] Initial oracle price
    # @param margin_table_id [Integer] Margin table id
    # @param only_isolated [Boolean] Whether the asset is isolated-margin only
    # @param max_gas [Integer, nil] Max gas in native-token wei; nil = current auction price
    # @param schema [Hash, nil] New-dex schema:
    #   { full_name:, collateral_token:, oracle_updater: nil, star_schema: nil }.
    #   `star_schema: { block_portfolio_margin: Boolean }` creates a HIP-3* venue; nil (default)
    #   creates a regular HIP-3 venue.
    # @raise [ArgumentError] if the schema has the removed `is_star:` key (the server ignores
    #   `isStar`, so the signature recovered to another address)
    # @return [Hash] Exchange response
    def perp_deploy_register_asset(dex:, coin:, sz_decimals:, oracle_px:, margin_table_id:, only_isolated:,
                                   max_gas: nil, schema: nil)
      asset_request = perp_deploy_asset_request(coin, sz_decimals, oracle_px, margin_table_id)
      asset_request[:onlyIsolated] = only_isolated
      perp_deploy_action(:registerAsset, perp_deploy_register_payload(asset_request, dex, max_gas, schema))
    end

    # Register a new asset with an explicit margin mode (`registerAsset2` variant).
    # @param margin_mode [String] "strictIsolated", "noCross", or "normal"
    # (other params as perp_deploy_register_asset)
    # @return [Hash] Exchange response
    def perp_deploy_register_asset2(dex:, coin:, sz_decimals:, oracle_px:, margin_table_id:, margin_mode:,
                                    max_gas: nil, schema: nil)
      asset_request = perp_deploy_asset_request(coin, sz_decimals, oracle_px, margin_table_id)
      asset_request[:marginMode] = margin_mode
      perp_deploy_action(:registerAsset2, perp_deploy_register_payload(asset_request, dex, max_gas, schema))
    end

    # Push oracle, mark, and external perp prices (`setOracle` variant; ≥2.5s between calls).
    # @param dex [String] Perp dex name
    # @param oracle_pxs [Hash{String=>String,Numeric}] coin => oracle price
    # @param all_mark_pxs [Array<Hash{String=>String,Numeric}>] 0-2 hashes of coin => mark price
    # @param external_perp_pxs [Hash{String=>String,Numeric}] coin => external perp price (must include all assets)
    # @return [Hash] Exchange response
    def perp_deploy_set_oracle(dex:, oracle_pxs:, all_mark_pxs:, external_perp_pxs:)
      perp_deploy_action(:setOracle, {
                           dex: dex,
                           oraclePxs: sorted_coin_pairs(oracle_pxs) { |px| perp_deploy_decimal(px) },
                           markPxs: all_mark_pxs.map { |pxs| sorted_coin_pairs(pxs) { |px| perp_deploy_decimal(px) } },
                           externalPerpPxs: sorted_coin_pairs(external_perp_pxs) { |px| perp_deploy_decimal(px) }
                         })
    end

    # Set per-asset funding multipliers (`setFundingMultipliers` variant).
    # @param multipliers [Hash{String=>String,Numeric}] coin => funding multiplier (0-10)
    # @return [Hash] Exchange response
    def perp_deploy_set_funding_multipliers(multipliers:)
      perp_deploy_action(:setFundingMultipliers, sorted_coin_pairs(multipliers) { |v| perp_deploy_decimal(v) })
    end

    # Set per-asset funding interest rates (`setFundingInterestRates` variant).
    # @param rates [Hash{String=>String,Numeric}] coin => 8h interest rate (-0.01..0.01)
    # @return [Hash] Exchange response
    def perp_deploy_set_funding_interest_rates(rates:)
      perp_deploy_action(:setFundingInterestRates, sorted_coin_pairs(rates) { |v| perp_deploy_decimal(v) })
    end

    # Set per-asset funding clamps (`setFundingClamps` variant).
    # @param clamps [Hash{String=>String,Numeric}] coin => 8h funding clamp (0..0.01; default 0.0003)
    # @return [Hash] Exchange response
    def perp_deploy_set_funding_clamps(clamps:)
      perp_deploy_action(:setFundingClamps, sorted_coin_pairs(clamps) { |v| perp_deploy_decimal(v) })
    end

    # Halt or resume trading on a HIP-3 asset (`haltTrading` variant).
    # @param coin [String] Full asset name
    # @param is_halted [Boolean] true halts trading, false resumes
    # @return [Hash] Exchange response
    def perp_deploy_halt_trading(coin:, is_halted:)
      perp_deploy_action(:haltTrading, { coin: coin, isHalted: is_halted })
    end

    # Insert a margin table on a HIP-3 perp dex (`insertMarginTable` variant).
    # Integer() coercion: Floats truncate; Strings use Ruby literal prefixes ('0x10' == 16).
    # @param dex [String] Perp dex name
    # @param description [String] Margin table description
    # @param margin_tiers [Array<Hash>] ≤3 tiers { lower_bound: Integer (1e-6 collateral units), max_leverage: 1..50 },
    #   increasing lower_bound / decreasing max_leverage; order preserved
    # @return [Hash] Exchange response
    def perp_deploy_insert_margin_table(dex:, description:, margin_tiers:)
      tiers = margin_tiers.map do |tier|
        { lowerBound: Integer(tier.fetch(:lower_bound)), maxLeverage: Integer(tier.fetch(:max_leverage)) }
      end
      perp_deploy_action(:insertMarginTable,
                         { dex: dex, marginTable: { description: description, marginTiers: tiers } })
    end

    # Assign margin tables to assets (`setMarginTableIds` variant).
    # @param margin_table_ids [Hash{String=>Integer}] coin => non-zero margin table id
    # @return [Hash] Exchange response
    def perp_deploy_set_margin_table_ids(margin_table_ids:)
      perp_deploy_action(:setMarginTableIds, sorted_coin_pairs(margin_table_ids) { |id| Integer(id) })
    end

    # Set per-asset margin modes (`setMarginModes` variant); modes are passed through verbatim.
    # @param margin_modes [Hash{String=>String}] coin => "strictIsolated" | "noCross" | "normal"
    # @return [Hash] Exchange response
    def perp_deploy_set_margin_modes(margin_modes:)
      perp_deploy_action(:setMarginModes, sorted_coin_pairs(margin_modes) { |mode| mode })
    end

    # Set per-asset open interest caps (`setOpenInterestCaps` variant; caps ≥ 1_000_000).
    # @param caps [Hash{String=>Integer,nil}] coin => OI cap notional in 1e-6 collateral units;
    #   nil removes the custom cap
    # @return [Hash] Exchange response
    def perp_deploy_set_open_interest_caps(caps:)
      perp_deploy_action(:setOpenInterestCaps, sorted_coin_pairs(caps) { |cap| cap.nil? ? nil : Integer(cap) })
    end

    # Set the fee recipient of a HIP-3 perp dex (`setFeeRecipient` variant).
    # @param dex [String] Perp dex name
    # @param fee_recipient [String] Fee recipient address (lowercased)
    # @return [Hash] Exchange response
    def perp_deploy_set_fee_recipient(dex:, fee_recipient:)
      perp_deploy_action(:setFeeRecipient, { dex: dex, feeRecipient: fee_recipient.downcase })
    end

    # Per-asset deployer fee share + growth mode (`setDeployerFees`; mainnet: one change per 30 days).
    # @param fees [Hash{String=>Hash}] coin => { scale: String|Numeric, growth_mode: Boolean };
    #   scale 0..3, or <10 with growth mode
    # @return [Hash] Exchange response
    def perp_deploy_set_deployer_fees(fees:)
      perp_deploy_action(:setDeployerFees, sorted_coin_pairs(fees) do |fee|
        { scale: perp_deploy_decimal(fee.fetch(:scale)), growthMode: fee.fetch(:growth_mode) }
      end)
    end

    # Grant or revoke sub-deployer permissions (`setSubDeployers` variant); entry order is preserved.
    # @param dex [String] Perp dex name
    # @param sub_deployers [Array<Hash>] { variant:, user:, allowed: Boolean }; variant is a String
    #   (e.g. "setOracle") or a Hash (e.g. { hip3Star: "order" }) passed through verbatim; user is lowercased
    # @return [Hash] Exchange response
    def perp_deploy_set_sub_deployers(dex:, sub_deployers:)
      entries = sub_deployers.map do |entry|
        { variant: entry.fetch(:variant), user: entry.fetch(:user).downcase, allowed: entry.fetch(:allowed) }
      end
      perp_deploy_action(:setSubDeployers, { dex: dex, subDeployers: entries })
    end

    # Set an asset's annotation (`setPerpAnnotation` variant).
    # @param coin [String] Full asset name
    # @param category [String] ≤15 chars
    # @param description [String] ≤400 chars
    # @param display_name [String, nil] ≤9 chars; nil sends null
    # @param keywords [Array<String>] ≤2 keywords, each ≤10 chars
    # @return [Hash] Exchange response
    def perp_deploy_set_perp_annotation(coin:, category:, description:, display_name: nil, keywords: [])
      perp_deploy_action(:setPerpAnnotation, {
                           coin: coin, category: category, description: description,
                           displayName: display_name, keywords: keywords
                         })
    end

    # Disable (shut down) a HIP-3 perp dex (`disableDex` variant).
    # @param dex [String] Name of the perp dex to disable
    # @return [Hash] Exchange response
    def perp_deploy_disable_dex(dex:)
      perp_deploy_action(:disableDex, dex)
    end

    # ---- Spot deploy (HIP-1 / HIP-2): one `spotDeploy` L1 action, one method per variant ----

    # Register a new spot token via the deploy gas auction (`spotDeploy.registerToken2`, L1).
    # On success `response.data` is the new token index.
    # @param token_name [String] Token ticker
    # @param sz_decimals [Integer] Size decimals
    # @param wei_decimals [Integer] Wei decimals
    # @param max_gas [Integer] Maximum auction gas the deployer will pay (HYPE wei units)
    # @param full_name [String, nil] Optional full name (omitted when nil)
    # Integer params accept an Integer or an integer String (coerced with Integer(); Floats are truncated).
    # @return [Hash] Exchange response
    def spot_deploy_register_token(token_name:, sz_decimals:, wei_decimals:, max_gas:, full_name: nil)
      register_token = {
        spec: { name: token_name, szDecimals: Integer(sz_decimals), weiDecimals: Integer(wei_decimals) },
        maxGas: Integer(max_gas)
      }
      register_token[:fullName] = full_name unless full_name.nil?
      spot_deploy_action(:registerToken2, register_token)
    end

    # Assign genesis balances for a deployed token (`spotDeploy.userGenesis`, L1). Repeatable.
    # @param token [Integer] Token index
    # @param user_and_wei [Array<Array(String, Integer|String)>] [[address, wei], ...]
    # @param existing_token_and_wei [Array<Array(Integer, Integer|String)>] [[token, wei], ...]
    # @param blacklist_users [Array<Array(String, Boolean)>, nil] Omitted when nil. The server rejects it
    #   (even []) unless both other lists are empty.
    # @return [Hash] Exchange response
    def spot_deploy_user_genesis(token:, user_and_wei:, existing_token_and_wei:, blacklist_users: nil)
      user_genesis = {
        token: Integer(token),
        userAndWei: user_and_wei.map { |user, wei| [user.downcase, wei_to_wire(wei)] },
        existingTokenAndWei: existing_token_and_wei.map { |existing, wei| [Integer(existing), wei_to_wire(wei)] }
      }
      unless blacklist_users.nil?
        user_genesis[:blacklistUsers] = blacklist_users.map { |user, blacklist| [user.downcase, blacklist] }
      end
      spot_deploy_action(:userGenesis, user_genesis)
    end

    # Finalize genesis for a deployed token (`spotDeploy.genesis`, L1).
    # @param token [Integer] Token index
    # @param max_supply [Integer, String] Maximum supply in wei (Float raises ArgumentError)
    # @param no_hyperliquidity [Boolean] Send `noHyperliquidity: true` (omitted when false)
    # @return [Hash] Exchange response
    def spot_deploy_genesis(token:, max_supply:, no_hyperliquidity: false)
      genesis = { token: Integer(token), maxSupply: wei_to_wire(max_supply) }
      genesis[:noHyperliquidity] = true if no_hyperliquidity
      spot_deploy_action(:genesis, genesis)
    end

    # Register a spot pair (`spotDeploy.registerSpot`, L1).
    # On success `response.data` is the new spot (pair) index.
    # @param base_token [Integer] Base token index
    # @param quote_token [Integer] Quote token index
    # @return [Hash] Exchange response
    def spot_deploy_register_spot(base_token:, quote_token:)
      spot_deploy_action(:registerSpot, { tokens: [Integer(base_token), Integer(quote_token)] })
    end

    # Seed Hyperliquidity for a spot pair (`spotDeploy.registerHyperliquidity`, L1).
    # @param spot [Integer] Spot (pair) index
    # @param start_px [Float, String] Starting price
    # @param order_sz [Float, String] Size of each order
    # @param n_orders [Integer] Number of orders
    # @param n_seeded_levels [Integer, nil] Number of seeded levels (omitted when nil)
    # @return [Hash] Exchange response
    def spot_deploy_register_hyperliquidity(spot:, start_px:, order_sz:, n_orders:, n_seeded_levels: nil)
      register = {
        spot: Integer(spot),
        startPx: float_to_wire(start_px),
        orderSz: float_to_wire(order_sz),
        nOrders: Integer(n_orders)
      }
      register[:nSeededLevels] = Integer(n_seeded_levels) unless n_seeded_levels.nil?
      spot_deploy_action(:registerHyperliquidity, register)
    end

    # Set the deployer trading fee share (`spotDeploy.setDeployerTradingFeeShare`, L1).
    # @param token [Integer] Token index
    # @param share [String] Percent string, e.g. "0.012%" or "100%" (may only decrease)
    # @return [Hash] Exchange response
    def spot_deploy_set_deployer_trading_fee_share(token:, share:)
      spot_deploy_action(:setDeployerTradingFeeShare, { token: Integer(token), share: share })
    end

    # Enable the freeze privilege (`spotDeploy.enableFreezePrivilege`, L1).
    # Must be sent before genesis (server: "Genesis error: genesis already happened").
    # @param token [Integer] Token index
    # @return [Hash] Exchange response
    def spot_deploy_enable_freeze_privilege(token:)
      spot_deploy_action(:enableFreezePrivilege, { token: Integer(token) })
    end

    # Freeze or unfreeze a user's balance of the token (`spotDeploy.freezeUser`, L1).
    # @param token [Integer] Token index
    # @param user [String] User address (lowercased)
    # @param freeze [Boolean] true to freeze, false to unfreeze
    # @return [Hash] Exchange response
    def spot_deploy_freeze_user(token:, user:, freeze:)
      spot_deploy_action(:freezeUser, { token: Integer(token), user: user.downcase, freeze: freeze })
    end

    # Permanently give up the freeze privilege (`spotDeploy.revokeFreezePrivilege`, L1).
    # @param token [Integer] Token index
    # @return [Hash] Exchange response
    def spot_deploy_revoke_freeze_privilege(token:)
      spot_deploy_action(:revokeFreezePrivilege, { token: Integer(token) })
    end

    # Make the token a permissionless quote token (`spotDeploy.enableQuoteToken`, L1).
    # Irreversible per protocol docs; requires zero deployer fee share and quote-token staking.
    # @param token [Integer] Token index
    # @return [Hash] Exchange response
    def spot_deploy_enable_quote_token(token:)
      spot_deploy_action(:enableQuoteToken, { token: Integer(token) })
    end

    # Disable the token as a quote token (`spotDeploy.disableQuoteToken`, L1).
    # @param token [Integer] Token index
    # @return [Hash] Exchange response
    def spot_deploy_disable_quote_token(token:)
      spot_deploy_action(:disableQuoteToken, { token: Integer(token) })
    end

    # Request linking a Core spot token to an ERC-20 on HyperEVM (`spotDeploy.requestEvmContract`, L1);
    # finalize with #finalize_evm_contract.
    # @param token [Integer] Token index
    # @param address [String] ERC-20 contract address (lowercased)
    # @param evm_extra_wei_decimals [Integer] EVM wei decimals minus Core wei decimals, in [-2, 18]
    # @return [Hash] Exchange response
    def spot_deploy_request_evm_contract(token:, address:, evm_extra_wei_decimals:)
      request = {
        token: Integer(token),
        address: address.downcase,
        evmExtraWeiDecimals: Integer(evm_extra_wei_decimals)
      }
      spot_deploy_action(:requestEvmContract, request)
    end

    # Set the token annotation (`spotDeploy.setTokenAnnotation`, L1). Changeable at most once per day.
    # @param token [Integer] Token index
    # @param category [String] Category
    # @param description [String] Description
    # @param keywords [Array<String>] Keywords
    # @param display_name [String, nil] Display name; nil is sent as JSON null
    # @return [Hash] Exchange response
    def spot_deploy_set_token_annotation(token:, category:, description:, keywords:, display_name: nil)
      annotation = { category: category, description: description, displayName: display_name, keywords: keywords }
      spot_deploy_action(:setTokenAnnotation, { token: Integer(token), annotation: annotation })
    end

    # Set the deployer label (`spotDeploy.setDeployerLabel`, L1).
    # Settable once per deployer; 2-4 lowercase chars, unique across deployers and perp dexs.
    # @param label [String] Label
    # @return [Hash] Exchange response
    def spot_deploy_set_deployer_label(label:)
      spot_deploy_action(:setDeployerLabel, { label: label })
    end

    # HIP-3* (testnet-only) star operations — perpDeploy action, star variant

    # Add (true) or remove (false) a user on a HIP-3* venue's allow-list
    # (`perpDeploy` L1 action, star proxy modifyApproval). Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param user [String] Proxied user address (lowercased)
    # @param approved [Boolean] true adds the user, false removes them and clears their flags
    # @return [Hash] Exchange response
    def star_modify_approval(dex:, user:, approved:)
      star_proxy_action(dex, user, { modifyApproval: approved })
    end

    # Allow or disallow a user to deposit to/withdraw from a HIP-3* venue's backstop liquidator
    # (`perpDeploy` L1 action, star proxy modifyBackstopLiquidatorApproval). Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param user [String] Proxied user address (lowercased)
    # @param allowed [Boolean] Allow the user to deposit to/withdraw from the venue's backstop liquidator
    # @return [Hash] Exchange response
    def star_modify_backstop_liquidator_approval(dex:, user:, allowed:)
      star_proxy_action(dex, user, { modifyBackstopLiquidatorApproval: allowed })
    end

    # Set or clear reduce-only mode for an approved user on a HIP-3* venue
    # (`perpDeploy` L1 action, star proxy setReduceOnly). Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param user [String] Proxied user address (lowercased)
    # @param reduce_only [Boolean] Restrict an approved user to reducing positions on the venue
    # @return [Hash] Exchange response
    def star_set_reduce_only(dex:, user:, reduce_only:)
      star_proxy_action(dex, user, { setReduceOnly: reduce_only })
    end

    # Cancel a user's resting orders on a HIP-3* venue
    # (`perpDeploy` L1 action, star proxy cancel). Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param user [String] Proxied user address (lowercased)
    # @param cancels [Array<Hash>] Array of { coin:, oid: } (the user's resting orders)
    # @return [Hash] Exchange response
    def star_cancel(dex:, user:, cancels:)
      cancel_wires = cancels.map { |c| { a: asset_index(c[:coin]), o: c[:oid] } }
      star_proxy_action(dex, user, { cancel: { cancels: cancel_wires } })
    end

    # Cancel all of a user's orders and TWAPs on a HIP-3* venue, optionally per coin
    # (`perpDeploy` L1 action, star proxy cancelAll). Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param user [String] Proxied user address (lowercased)
    # @param coins [Array<String>, nil] Coins to cancel orders/TWAPs for (1-10); nil cancels all (sends null)
    # @return [Hash] Exchange response
    def star_cancel_all(dex:, user:, coins: nil)
      assets = coins&.map { |coin| asset_index(coin) }
      star_proxy_action(dex, user, { cancelAll: { assets: assets } })
    end

    # Place orders on behalf of a user on a HIP-3* venue
    # (`perpDeploy` L1 action, star proxy order). Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param user [String] Proxied user address (lowercased)
    # @param orders [Array<Hash>] bulk_orders-shaped hashes (:coin, :is_buy, :size, :limit_px,
    #   :order_type, :reduce_only, :cloid); :reduce_only defaults to true (server requires reduce-only)
    # @param grouping [String] Order grouping (default "na")
    # @return [Hash] Exchange response
    def star_order(dex:, user:, orders:, grouping: 'na')
      order_wires = orders.map do |o|
        build_order_wire(
          coin: o[:coin],
          is_buy: o[:is_buy],
          size: o[:size],
          limit_px: o[:limit_px],
          order_type: o[:order_type] || { limit: { tif: 'Gtc' } },
          reduce_only: o.fetch(:reduce_only, true),
          cloid: o[:cloid]
        )
      end
      star_proxy_action(dex, user, { order: { orders: order_wires, grouping: grouping } })
    end

    # Send collateral from a user to another address on the same HIP-3* venue
    # (`perpDeploy` L1 action, star proxy sendAsset). Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param user [String] Proxied (sending) user address (lowercased)
    # @param destination [String] Recipient address on the same venue (lowercased)
    # @param amount [String, Numeric] Collateral amount; Strings sent verbatim, Numerics via float_to_wire
    #   (perp_deploy_decimal)
    # @return [Hash] Exchange response
    def star_send_asset(dex:, user:, destination:, amount:)
      send_asset = { destination: destination.downcase, amount: perp_deploy_decimal(amount) }
      star_proxy_action(dex, user, { sendAsset: send_asset })
    end

    # Set HIP-3* spot oracle prices (`perpDeploy` L1 action, star setOracle). Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param oracle_pxs [Hash{String=>String,Numeric}] Dex-prefixed coin => price; sorted by coin.
    #   Strings are sent verbatim, Numerics normalized via float_to_wire (perp_deploy_decimal)
    # @return [Hash] Exchange response
    def star_set_oracle(dex:, oracle_pxs:)
      star_action(dex, { setOracle: { oraclePxs: sorted_coin_pairs(oracle_pxs) { |px| perp_deploy_decimal(px) } } })
    end

    # Change a HIP-3* venue's blockPortfolioMargin schema setting (`perpDeploy` L1 action, star
    # blockPortfolioMargin). Applies immediately to all users, including portfolio-margin users with
    # positions or resting orders on the venue. Testnet-only.
    # @param dex [String] HIP-3* perp dex name
    # @param block [Boolean] true restricts portfolio-margin users on the venue to reduce-only
    #   (as setReduceOnly does); false lifts the restriction
    # @return [Hash] Exchange response
    def star_block_portfolio_margin(dex:, block:)
      star_action(dex, { blockPortfolioMargin: block })
    end

    # Clear the asset metadata cache
    # Call this if metadata has been updated
    def reload_metadata!
      @asset_cache = nil
    end

    private

    # Build order wire format
    def build_order_wire(coin:, is_buy:, size:, limit_px:, order_type:, reduce_only:, cloid:)
      wire = {
        a: asset_index(coin),
        b: is_buy,
        p: float_to_wire(limit_px),
        s: float_to_wire(size),
        r: reduce_only,
        t: order_type_to_wire(order_type)
      }
      wire[:c] = normalize_cloid(cloid) if cloid
      wire
    end

    # Get current timestamp in milliseconds
    def timestamp_ms
      Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)
    end

    # Find a position for a coin
    def find_position(coin, address)
      dex_prefix = extract_dex_prefix(coin)
      state = dex_prefix ? @info.user_state(address, dex: dex_prefix) : @info.user_state(address)
      state['assetPositions']&.find { |pos| pos.dig('position', 'coin') == coin }
    end

    # Get mid price for a coin
    def get_mid_price(coin)
      dex_prefix = extract_dex_prefix(coin)
      mids = dex_prefix ? @info.all_mids(dex: dex_prefix) : @info.all_mids
      mid = mids[coin]&.to_f
      raise ArgumentError, "Unknown asset or no price available: #{coin}" unless mid&.positive?

      mid
    end

    # Get asset index for a coin symbol
    # @param coin [String] Asset symbol (supports HIP-3 prefixed names like "xyz:GOLD")
    # @return [Integer] Asset index
    def asset_index(coin)
      load_asset_cache unless @asset_cache

      # If not found and has a dex prefix (e.g., "xyz:GOLD"), try loading that dex
      unless @asset_cache[:indices][coin]
        dex_prefix = extract_dex_prefix(coin)
        load_hip3_dex_cache(dex_prefix) if dex_prefix && !@loaded_dexes&.include?(dex_prefix)
      end

      @asset_cache[:indices][coin] || raise(ArgumentError, "Unknown asset: #{coin}")
    end

    # Get asset metadata for a coin symbol
    # @param coin [String] Asset symbol (supports HIP-3 prefixed names like "xyz:GOLD")
    # @return [Hash] Asset metadata with :sz_decimals and :is_spot
    def asset_metadata(coin)
      load_asset_cache unless @asset_cache

      # If not found and has a dex prefix, try loading that dex
      unless @asset_cache[:metadata][coin]
        dex_prefix = extract_dex_prefix(coin)
        load_hip3_dex_cache(dex_prefix) if dex_prefix && !@loaded_dexes&.include?(dex_prefix)
      end

      @asset_cache[:metadata][coin] || raise(ArgumentError, "Unknown asset: #{coin}")
    end

    # Extract dex prefix from a coin name (e.g., "xyz:GOLD" -> "xyz")
    # @param coin [String] Coin name
    # @return [String, nil] Dex prefix or nil if no prefix
    def extract_dex_prefix(coin)
      return nil unless coin.include?(':')

      prefix = coin.split(':').first
      # Spot pairs like "PURR/USDC" don't count as dex prefixes
      return nil if prefix.include?('/')

      prefix
    end

    # Load asset metadata from Info API (perps and spot)
    def load_asset_cache
      @asset_cache = { indices: {}, metadata: {} }
      @loaded_dexes = Set.new

      load_perp_assets
      load_spot_assets
    end

    def load_perp_assets
      @info.meta['universe'].each_with_index do |asset, index|
        cache_asset(asset['name'], index, asset['szDecimals'], is_spot: false)
      end
    end

    # spotMeta carries szDecimals on tokens[], not on universe[] pairs; a pair's
    # size decimals are its base token's (pair['tokens'][0], matched by token index).
    def load_spot_assets
      spot_meta = @info.spot_meta
      tokens_by_index = spot_meta['tokens'].to_h { |token| [token['index'], token] }
      spot_meta['universe'].each_with_index do |pair, index|
        base_index = pair['tokens'][0]
        base_token = tokens_by_index[base_index]
        raise Error, "spotMeta pair #{pair['name']} references unknown base token index #{base_index}" unless base_token

        cache_asset(pair['name'], index + SPOT_ASSET_THRESHOLD, base_token['szDecimals'], is_spot: true)
      end
    end

    def cache_asset(name, index, sz_decimals, is_spot:, dex: nil)
      @asset_cache[:indices][name] = index
      @asset_cache[:metadata][name] = { sz_decimals: sz_decimals, is_spot: is_spot, dex: dex }.compact
    end

    # Load asset metadata for a HIP-3 dex
    # HIP-3 asset IDs use formula: 100000 + perp_dex_index * 10000 + index_in_meta
    # @param dex [String] Dex name (e.g., "xyz")
    def load_hip3_dex_cache(dex)
      return if @loaded_dexes.include?(dex)

      @loaded_dexes.add(dex)

      # Get perp_dex_index from perp_dexs list (position in array)
      perp_dexs = @info.perp_dexs
      perp_dex_index = perp_dexs.index { |d| d && d['name'] == dex }
      return unless perp_dex_index

      @info.meta(dex: dex)['universe']&.each_with_index do |asset, index|
        hip3_asset_id = 100_000 + (perp_dex_index * 10_000) + index
        cache_asset(asset['name'], hip3_asset_id, asset['szDecimals'], is_spot: false, dex: dex)
      end
    end

    # Convert float to wire format (string representation)
    # Maintains parity with official Python SDK
    # - 8 decimal precision
    # - Rounding tolerance validation (1e-12)
    # - Decimal normalization (remove trailing zeros)
    # @param value [String, Numeric] Value to convert
    # @return [String] Wire format string
    def float_to_wire(value)
      decimal = BigDecimal(value.to_s)

      # Format to 8 decimal places
      rounded_str = format('%.8f', decimal)
      rounded = BigDecimal(rounded_str)

      # Validate rounding tolerance
      raise ArgumentError, "float_to_wire causes rounding: #{value}" if (rounded - decimal).abs >= BigDecimal('1e-12')

      # Negative zero edge case
      rounded_str = '0.00000000' if rounded_str == '-0.00000000'

      # Normalize: remove trailing zeros and unnecessary decimal point
      # BigDecimal#to_s('F') gives fixed-point notation
      normalized = BigDecimal(rounded_str).to_s('F')
      # Remove trailing zeros after decimal point, and trailing decimal point
      normalized.sub(/(\.\d*?)0+\z/, '\1').sub(/\.\z/, '')
    end

    # Sign and post a HIP-4 `outcomeDeploy` L1 action. Key order type, venue, operation is load-bearing.
    def outcome_deploy_action(venue, operation)
      nonce = timestamp_ms
      action = { type: 'outcomeDeploy', venue: venue, operation: operation }
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    # Sign and post an `activateOutcomeDeployer` L1 action with the given enum variant.
    def outcome_deployer_activation(variant)
      nonce = timestamp_ms
      action = { type: 'activateOutcomeDeployer' }.merge(variant)
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    # Template instance { id, keywordToValue[, deployerFeeScale] } (fee scale only on
    # standalone/question instances, never on named-outcome instances).
    def outcome_template_instance(template_id, keyword_to_value, deployer_fee_scale = nil)
      instance = { id: template_id, keywordToValue: outcome_keyword_pairs(keyword_to_value) }
      instance[:deployerFeeScale] = outcome_decimal_wire(deployer_fee_scale) unless deployer_fee_scale.nil?
      instance
    end

    # Hash or [[k, v], ...] -> [[String, String], ...] sorted by keyword (signed list must be sorted).
    def outcome_keyword_pairs(keyword_to_value)
      keyword_to_value.to_a.map { |keyword, value| [keyword.to_s, value.to_s] }.sort_by(&:first)
    end

    # Decimal string for HIP-4 fee scales / settle fractions: Strings verbatim, Numerics via float_to_wire.
    def outcome_decimal_wire(value)
      value.is_a?(String) ? value : float_to_wire(value)
    end

    # One settlement entry; key order outcome, settleFraction, details, nameAndDescription, sideNames.
    def outcome_settlement(outcome:, settle_fraction:, name:, description:, side_names:, details: '')
      {
        outcome: outcome.to_i,
        settleFraction: outcome_decimal_wire(settle_fraction),
        details: details,
        nameAndDescription: [name, description],
        sideNames: side_names.map(&:to_s)
      }
    end

    # Convert an integer wei amount to its wire string. Integers are stringified exactly and
    # Strings pass through verbatim. Floats are rejected (Float#to_s gives "1.0e+16" / "100.0" forms).
    # @param value [Integer, String] Amount in wei
    # @return [String]
    # @raise [ArgumentError] For any other type
    def wei_to_wire(value)
      case value
      when Integer then value.to_s
      when String then value
      else raise ArgumentError, "wei amount must be an Integer or String, got #{value.inspect}"
      end
    end

    # Calculate slippage price for market orders
    # Maintains parity with official Python SDK
    # 1. Apply slippage to mid price
    # 2. Round to 5 significant figures
    # 3. Round to asset-specific decimal places
    # @param coin [String] Asset symbol
    # @param mid [Float] Current mid price
    # @param is_buy [Boolean] True for buy
    # @param slippage [Float] Slippage tolerance
    # @return [String] Formatted price string
    def calculate_slippage_price(coin, mid, is_buy, slippage)
      # Apply slippage
      px = is_buy ? mid * (1 + slippage) : mid * (1 - slippage)

      # Get asset metadata
      metadata = asset_metadata(coin)
      sz_decimals = metadata[:sz_decimals]
      is_spot = metadata[:is_spot]

      # Round to 5 significant figures first
      sig_figs_str = format('%.5g', px)
      sig_figs_price = sig_figs_str.to_f

      # Calculate decimal places: (6 for perp, 8 for spot) - szDecimals
      base_decimals = is_spot ? 8 : 6
      decimal_places = [base_decimals - sz_decimals, 0].max

      # Round to decimal places like Python's round(): correctly rounded on the exact binary value, ties to
      # even (Float#round rounds ties half-up and misrounds e.g. 2.675 -> 2.68)
      rounded = sig_figs_price.to_r.round(decimal_places, half: :even).to_f

      # Format with fixed decimal places
      format("%.#{decimal_places}f", rounded)
    end

    # Normalize an order ID to the correct wire format
    # @param oid [Integer, Cloid, String] Order ID or client order ID
    # @return [Integer, String] Normalized order ID
    def normalize_oid(oid)
      case oid
      when Integer then oid
      when Cloid then oid.to_raw
      when String then normalize_cloid(oid)
      else raise ArgumentError, "oid must be Integer, Cloid, or String. Got: #{oid.class}"
      end
    end

    # Convert a float USD amount to an integer (scaled by 10^6)
    # @param value [Numeric] USD amount
    # @return [Integer] Scaled integer value
    def float_to_usd_int(value)
      scaled = value.to_f * 1_000_000
      rounded = scaled.round
      raise ArgumentError, "float_to_usd_int causes rounding: #{value}" if (rounded - scaled).abs >= 1e-3

      rounded
    end

    # Convert cloid to raw string format
    # @param cloid [Cloid, String, nil] Client order ID
    # @return [String, nil] Raw cloid string
    def normalize_cloid(cloid)
      case cloid
      when nil
        nil
      when Cloid
        cloid.to_raw
      when String
        # Validate format
        unless cloid.match?(/\A0x[0-9a-fA-F]{32}\z/i)
          raise ArgumentError,
                "cloid must be '0x' followed by 32 hex characters (16 bytes). Got: #{cloid.inspect}"
        end
        cloid.downcase
      else
        raise ArgumentError, "cloid must be Cloid, String, or nil. Got: #{cloid.class}"
      end
    end

    # Normalize builder fee config for inclusion in action payload
    # @param builder [Hash] Builder config with :b (address) and :f (fee)
    # @return [Hash] Normalized builder config with lowercased address
    def normalize_builder(builder)
      { b: builder[:b].downcase, f: builder[:f] }
    end

    # Sign and post a `perpDeploy` L1 action: { type: 'perpDeploy', <variant_key> => payload }.
    def perp_deploy_action(variant_key, payload)
      nonce = timestamp_ms
      action = { type: 'perpDeploy', variant_key => payload }
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    def perp_deploy_asset_request(coin, sz_decimals, oracle_px, margin_table_id)
      { coin: coin, szDecimals: Integer(sz_decimals), oraclePx: perp_deploy_decimal(oracle_px),
        marginTableId: Integer(margin_table_id) }
    end

    # Key order maxGas, assetRequest, dex, schema; nil maxGas/schema are sent as null.
    def perp_deploy_register_payload(asset_request, dex, max_gas, schema)
      { maxGas: max_gas.nil? ? nil : Integer(max_gas), assetRequest: asset_request, dex: dex,
        schema: perp_dex_schema_wire(schema) }
    end

    def perp_dex_schema_wire(schema)
      return nil if schema.nil?
      if schema.key?(:is_star)
        raise ArgumentError, 'schema is_star: is no longer accepted by the API; ' \
                             'use star_schema: { block_portfolio_margin: } instead'
      end

      wire = {
        fullName: schema.fetch(:full_name),
        collateralToken: Integer(schema.fetch(:collateral_token)),
        oracleUpdater: schema[:oracle_updater]&.downcase
      }
      wire[:starSchema] = star_schema_wire(schema[:star_schema]) unless schema[:star_schema].nil?
      wire
    end

    # The server drops a null `starSchema` before hashing, so nil is omitted, never sent as null.
    def star_schema_wire(star_schema)
      { blockPortfolioMargin: star_schema.fetch(:block_portfolio_margin) }
    end

    # Hash (or [coin, value] pairs) -> [[coin, converted], ...] sorted by coin.
    def sorted_coin_pairs(pairs)
      pairs.to_h.map { |coin, value| [coin.to_s, yield(value)] }.sort_by(&:first)
    end

    # String sent verbatim (Python parity); Numeric normalized via float_to_wire.
    def perp_deploy_decimal(value)
      case value
      when String then value
      when Numeric then float_to_wire(value)
      else raise ArgumentError, "decimal must be String or Numeric. Got: #{value.class}"
      end
    end

    # HIP-3* star operation envelope: { type: 'perpDeploy', star: { dex:, operation: } }
    def star_action(dex, operation)
      perp_deploy_action(:star, { dex: dex, operation: operation })
    end

    # HIP-3* proxied user operation: operation { proxy: [user, proxy_operation] }
    def star_proxy_action(dex, user, proxy_operation)
      star_action(dex, { proxy: [user.downcase, proxy_operation] })
    end

    # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    # Convert order type to wire format
    # @param order_type [Hash] Order type configuration
    # @return [Hash] Wire format order type
    def order_type_to_wire(order_type)
      if order_type[:limit]
        { limit: { tif: order_type[:limit][:tif] || 'Gtc' } }
      elsif order_type[:trigger]
        trigger = order_type[:trigger]

        # Validate required fields
        raise ArgumentError, 'Trigger orders require :trigger_px' unless trigger[:trigger_px]
        raise ArgumentError, 'Trigger orders require :tpsl' unless trigger[:tpsl]
        unless %w[tp sl].include?(trigger[:tpsl])
          raise ArgumentError, "tpsl must be 'tp' or 'sl', got: #{trigger[:tpsl]}"
        end

        {
          trigger: {
            isMarket: trigger[:is_market] || false,
            triggerPx: float_to_wire(trigger[:trigger_px]),
            tpsl: trigger[:tpsl]
          }
        }
      else
        raise ArgumentError, 'order_type must specify :limit or :trigger'
      end
    end
    # rubocop:enable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

    # Build, sign, and post a `CSignerAction` L1 action whose variant key carries null.
    # @param variant [Symbol] :jailSelf or :unjailSelf
    def c_signer_action(variant)
      nonce = timestamp_ms
      action = { type: 'CSignerAction', variant => nil }
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Build, sign, and post a `CValidatorAction` L1 action. `type` is always the first key.
    # @param variant_body [Hash] Exactly one of { register: {...} }, { changeProfile: {...} }, { unregister: nil }
    def c_validator_action(variant_body)
      nonce = timestamp_ms
      action = { type: 'CValidatorAction' }.merge(variant_body)
      signature = @signer.sign_l1_action(
        action, nonce,
        expires_after: @expires_after
      )
      post_action(action, signature, nonce, nil)
    end

    # Build, sign (L1), and post a `spotDeploy` action with a single variant key.
    # `type` must be inserted first: msgpack preserves Hash order and the server hashes it.
    # @param variant [Symbol] Variant key, e.g. :registerToken2
    # @param payload [Hash, Array] Variant payload
    # @return [Hash] Exchange response
    def spot_deploy_action(variant, payload)
      nonce = timestamp_ms
      action = { type: 'spotDeploy', variant => payload }
      signature = @signer.sign_l1_action(action, nonce, expires_after: @expires_after)
      post_action(action, signature, nonce, nil)
    end

    # Post an action to the exchange endpoint
    def post_action(action, signature, nonce, vault_address)
      payload = {
        action: action,
        nonce: nonce,
        signature: signature
      }
      payload[:vaultAddress] = vault_address if vault_address
      payload[:expiresAfter] = @expires_after if @expires_after

      @client.post(Constants::EXCHANGE_ENDPOINT, payload)
    end
  end
end
