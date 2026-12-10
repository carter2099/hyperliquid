## [Ruby Hyperliquid SDK Changelog]

## [2.0.2] - 2026-12-10

### Security

- `hyperliquid` now requires `httpx` `~> 1.9, >= 1.9.1`. httpx releases before 1.9.1 are affected by CVE-2026-129784 (GHSA-jgqw-w3x2-9h6q, possible remote code execution). The SDK never calls httpx itself, but `eth` 0.5.16 and later depend on it and load it with `require "eth"`. Applications installing this gem now resolve a fixed httpx; run `bundle update hyperliquid httpx` to pick it up.
- The development and CI lockfile now uses httpx 1.9.1 and addressable 2.10.0 (CVE-2026-141524 through CVE-2026-141539). addressable is a test-only dependency and is not installed with the gem.

### Changed

- `Info#user_star_state` now documents that the API returns `nil` for a user restricted to non-HIP-3\* assets, such as a user never approved on any HIP-3\* venue. The API used to answer `{"dexToState" => []}` for these users.

## [2.0.1] - 2026-10-30

### Security

- `hyperliquid` now requires `rbsecp256k1` `~> 6.0, >= 6.0.1`. rbsecp256k1 6.0.1 and later require rubyzip `~> 3.4`, so applications installing this gem resolve a rubyzip release fixed for GHSA-47m2-wp7j-p9vc (CVE-2026-85396); run `bundle update hyperliquid rbsecp256k1 rubyzip` to pick it up. This also requires `eth` 0.5.11 or later, because eth 0.5.0–0.5.10 required rbsecp256k1 5.x.
- The development and CI lockfile now uses `rbsecp256k1` 6.0.2 from RubyGems instead of the `carter2099/rbsecp256k1` fork. Applications that added the fork line from the 1.9.2 README can remove it; keeping it also satisfies the new requirement.

### Fixed

- `Info#user_subaccounts` sent `type: "subaccounts"`, which the API rejects with 422; it now sends `subAccounts`, matching the Python SDK. Its documented return value is now an array of sub-account hashes, or `nil` when the user has none.

## [2.0.0] - 2026-10-02

### Breaking

- `Exchange#activate_outcome_deployer` now takes `venue_name:` and sends the protocol's `activate: { venueName }` form. The previous `is_deactivate:` keyword sent a shape the exchange never accepted and has been removed; use the new `Exchange#deactivate_outcome_deployer` to deactivate.
- `Info#aligned_quote_token_info` has been removed. The API stopped serving `alignedQuoteTokenInfo` (mainnet and testnet return HTTP 422), so every call already failed.
- `WS::Client#subscribe` raises `Hyperliquid::WebSocketError` for a subscription that conflicts with an active one on a channel whose messages do not say which subscription they belong to: a second user on `orderUpdates`, `userEvents` or `notification`, or a second `aggregateByTime` (`userFills`) / `ignorePortfolioMargin` (`spotState`) value for the same user. Previously both callbacks silently received each other's messages.
- `Hyperliquid.new(private_key:)` and `Signing::Signer` raise `ArgumentError` unless the key is 64 hex characters, optionally `0x`-prefixed. Empty strings and malformed keys are no longer accepted (the error never echoes the key).

### Added

- HIP-3 perp deployer actions (`perpDeploy`): `perp_deploy_register_asset`, `perp_deploy_register_asset2`, `perp_deploy_set_oracle`, `perp_deploy_set_funding_multipliers`, `perp_deploy_set_funding_interest_rates`, `perp_deploy_set_funding_clamps`, `perp_deploy_halt_trading`, `perp_deploy_insert_margin_table`, `perp_deploy_set_margin_table_ids`, `perp_deploy_set_margin_modes`, `perp_deploy_set_open_interest_caps`, `perp_deploy_set_fee_recipient`, `perp_deploy_set_deployer_fees`, `perp_deploy_set_sub_deployers`, `perp_deploy_set_perp_annotation`, `perp_deploy_disable_dex`.
- HIP-3\* star operations (testnet): `star_modify_approval`, `star_modify_backstop_liquidator_approval`, `star_set_reduce_only`, `star_cancel`, `star_cancel_all`, `star_order`, `star_send_asset`, `star_set_oracle`, and `Info#user_star_state`.
- HIP-1/HIP-2 spot deployer actions (`spotDeploy`): `spot_deploy_register_token`, `spot_deploy_user_genesis` (with `blacklist_users:`), `spot_deploy_genesis`, `spot_deploy_register_spot`, `spot_deploy_register_hyperliquidity`, `spot_deploy_set_deployer_trading_fee_share`, `spot_deploy_enable_freeze_privilege`, `spot_deploy_freeze_user`, `spot_deploy_revoke_freeze_privilege`, `spot_deploy_enable_quote_token`, `spot_deploy_disable_quote_token`, `spot_deploy_request_evm_contract`, `spot_deploy_set_token_annotation`, `spot_deploy_set_deployer_label`.
- HIP-4 outcome deployer actions: `deactivate_outcome_deployer`, `register_standalone_outcome_from_template`, `register_question_from_template`, `register_and_associate_named_outcome_from_template`, `settle_outcome`, `settle_question`, `set_outcome_sub_deployers`; and `Info#outcome_deployer_limits`.
- Validator-operator actions: `c_signer_jail_self`, `c_signer_unjail_self`, `c_validator_register`, `c_validator_change_profile`, `c_validator_unregister`, `validator_l1_stream`.
- `Exchange#trailing_stop`.
- 18 WebSocket channels: `userNonFundingLedgerUpdates`, `userTwapSliceFills`, `userTwapHistory`, `userHistoricalOrders`, `allDexsClearinghouseState`, `webData3`, `clearinghouseState`, `openOrders`, `twapStates`, `spotState`, `notification`, `activeAssetCtx` (spot updates arrive on `activeSpotAssetCtx` and are routed transparently), `activeAssetData`, `assetCtxs`, `allDexsAssetCtxs`, `spotAssetCtxs`, `outcomeMetaUpdates`, and `fastAssetCtxs` (base64 + raw-DEFLATE frames are decoded before the callback).
- All new actions support `expires_after` and match the official Python SDK's signatures byte for byte where Python has the action.

### Fixed

- `create_sub_account`, `sub_account_transfer`, `sub_account_spot_transfer`, `vault_transfer` and `set_referrer` now include `expires_after` in the signed hash; with `expires_after` set they were previously rejected or attributed to the wrong signer.
- Spot `market_order`/`market_close` read each pair's size decimals from its base token (the API never sends `szDecimals` on spotMeta pairs), so spot slippage prices now match the Python SDK.
- Market-order slippage prices round ties to even on the exact binary value, like the Python SDK (some prices came out one tick higher).
- `retry_enabled: true` now retries `/info` and explorer reads on 429/502/503/504, connection failures and timeouts (it previously retried nothing); `/exchange` is never retried. The `timeout:` option now also limits how long the SDK waits for a response.
- `WS::Client` reconnects with backoff when the server closes the connection (previously subscriptions silently stopped), `close` no longer reports a spurious "queue closed" error, subscribing after `close` delivers messages again, a pending reconnect no longer opens a second connection after `close` + `connect`, and each subscription is sent once on open.
- WebSocket subscription ids are unique across the main-API and explorer connections (`unsubscribe(id)` could remove the wrong subscription), and `userEvents` subscriptions now receive events (the server sends them on channel `user`).
- Documentation for `Exchange#user_set_abstraction` (takes `unifiedAccount` / `portfolioMargin` / `disabled`) and `Exchange#schedule_cancel` (`time: nil` removes the scheduled cancel).

### Changed

- The gem declares `bigdecimal` (>= 3.1) as a runtime dependency; it was already required at load time.
- The packaged gem contains only `lib/`, `docs/`, `README.md`, `CHANGELOG.md`, `LICENSE.txt` and `SECURITY.md`, every file world-readable (1.9.2 shipped `version.rb`, `CHANGELOG.md` and `CLAUDE.md` as owner-only).
- `docs/API.md` lists every public method with full signatures and `docs/WS.md` covers both WebSocket transports and every channel.

### Security

- `Signing::Signer`, `Exchange` and the SDK object redact `inspect`/`to_s` to address and network, so private keys cannot appear in logs or exception messages.

## [1.9.2] - 2026-09-29

### Security

- The development and CI lockfile now builds `rbsecp256k1` from the `carter2099/rbsecp256k1` fork (6.1.0, pinned by commit), which allows rubyzip 3.x and bundles libsecp256k1 0.8.0; rubyzip moves from 2.4.1 to 3.7.0, clearing GHSA-47m2-wp7j-p9vc (CVE-2026-85396) for this repository.
- **Residual exposure for gem consumers:** a gemspec cannot declare git sources, so applications installing the published gem still resolve rubygems `rbsecp256k1` 6.0.0 (via `eth ~> 0.5`), which pins `rubyzip ~> 2.3`. rbsecp256k1 uses rubyzip only at install time, to unpack its SHA-256-pinned libsecp256k1 archive; the SDK never loads rubyzip at runtime. Applications that want rubyzip 3.x now can add the same `gem 'rbsecp256k1', github: 'carter2099/rbsecp256k1', ref: 'bbfe3e346828e39d13aa590cca7cc74f663d2fde'` line to their own Gemfile.

### Release

- 1.9.1 was tagged and has a GitHub Release but was never published to RubyGems; 1.9.2 supersedes it and includes all of its changes.

## [1.9.1] - 2026-09-29

### Security

- Updated locked development and CI dependencies to patched releases: faraday 2.14.3, addressable 2.9.0, erb 6.0.1.1, json 2.19.9, msgpack 1.8.5, rexml 3.4.2 and uri 1.0.4. The gem's runtime constraints are unchanged; applications pick up the fixes by updating their own lockfiles.
- Known remaining advisory: rubyzip GHSA-47m2-wp7j-p9vc (CVE-2026-85396) stays at 2.4.1 because `eth` requires `rbsecp256k1 ~> 6.0`, whose latest release (6.0.0) pins `rubyzip ~> 2.3`. rbsecp256k1 uses rubyzip only at install time, to unpack its SHA-256-pinned libsecp256k1 archive; the SDK never loads rubyzip at runtime.

### Tooling

- Updated RuboCop to 1.91.0, rake to 13.4.2, rspec to 3.13.2, webmock to 3.26.4, irb to 1.18.0 and faraday-retry to 2.4.0.
- Updated GitHub Actions to `actions/checkout@v7` and `softprops/action-gh-release@v3`.

## [1.9.0] - 2026-08-31

### New Exchange actions

- `Exchange#activate_outcome_deployer(is_deactivate:)` activates or deactivates a HIP-4 outcome deployer.

### New Info methods

- `Info#outcome_templates` retrieves HIP-4 prediction-market deployer templates.
- `Info#usdc_routing` retrieves the active USDC deposit and withdrawal routing configuration.

### Extended API support

- Added fast-cancel support to `Exchange#cancel`, `Exchange#cancel_by_cloid`, and `l2Book` WebSocket subscriptions.
- Added always-place support to individual `Exchange#modify_order` and `Exchange#batch_modify` entries.
- Added optional sub-account routing to `Exchange#usd_class_transfer`.
- Added optional trigger and stop-price details to `Exchange#twap_order`.
- Added optional destination routing to `Exchange#reserve_request_weight`.
- Added optional DEX selection to `Info#margin_table`.

### Tooling

- Added weekly Dependabot checks for Bundler and GitHub Actions dependencies.
- Updated the repository Ruby version to 3.4.10.

## [1.8.0] - 2026-06-16

### New WebSocket endpoints

- `WS::Client#subscribe_explorer_block` — subscribe to Explorer WebSocket for block notifications. Uses a separate connection, queue, dispatch thread, and ping thread from the main API WebSocket to avoid cross-contamination.
- `WS::Client#subscribe_explorer_txs` — subscribe to Explorer WebSocket for transaction notifications. Same dual-transport architecture; messages arrive as bare arrays duck-typed by field presence.

### Fixes

- Wired `test_20_explorer_ws` into the automated integration suite (was previously only in `test_all.rb`).

## [1.7.0] - 2026-06-11

### New Exchange actions

- `Exchange#authorize_aqav2_role(token:, role:)` — L1 action authorizing an AQAv2 role (e.g. `"treasury"`); supports `expires_after`.
- `Exchange#staking_link_disable_trading_user(trading_user:)` — user-signed action linking a staking account to a trading user (irreversible). Adds `STAKING_LINK_DISABLE_TRADING_USER_TYPES`.
- `Exchange#finalize_evm_contract(input:)` — L1 action linking a HyperCore spot token to a HyperEVM ERC-20 contract. Accepts a `Hash` (`{create: {nonce:}}`) or string variant (`"firstStorageSlot"` / `"customStorageSlot"`).
- HIP-4 `userOutcome` variants (L1 actions, not user-signed): `split_outcome(question:, outcome:, amount:)`, `merge_outcome(question:, amount:)`, `merge_question(question:, amount:)`, `negate_outcome(question:, outcome:, amount:)`. `merge_outcome` and `merge_question` accept `amount: nil` for the max-available case.

### New Info methods

- `Info#settled_outcome(outcome:)` — returns settled prediction-market outcome data.

### Fixes

- `Signing::MultiSig.payload_action` now normalizes `userSetAbstraction` long-form abstraction values (`"disabled"`, `"unifiedAccount"`, `"portfolioMargin"`) to their wire enum equivalents (`"i"`, `"u"`, `"p"`) in the L1 payload posted to `/exchange`, matching Python SDK 0.24.0. Pre-translated short codes pass through unchanged.

## [1.6.0] - 2026-05-26

### New Exchange actions

- `Exchange#twap_order(asset:, is_buy:, sz:, reduce_only:, minutes:, randomize:, ...)` — L1 action that places a TWAP order with the nested `twap` dict shape (`a`/`b`/`s`/`r`/`m`/`t`). Size via `float_to_wire`; supports `vault_address`.
- `Exchange#twap_cancel(asset:, twap_id:, ...)` — L1 action that cancels an active TWAP by asset index + twap id; supports `vault_address`.
- `Exchange#reserve_request_weight(weight:, ...)` — L1 action with a weight-only body; supports `expires_after`, no `vault_address` per TS schema.
- `Exchange#c_deposit(wei:)` — user-signed action depositing native HYPE to staking. Adds `C_DEPOSIT_TYPES`.
- `Exchange#c_withdraw(wei:)` — user-signed action withdrawing native HYPE from staking. Adds `C_WITHDRAW_TYPES`.
- `Exchange#user_portfolio_margin(user:, enabled:)` — user-signed action toggling cross-portfolio-margin mode. Adds `USER_PORTFOLIO_MARGIN_TYPES`.
- `Exchange#spot_user(opt_out:)` — L1 action toggling spot-dusting opt-out (wraps the wire-shape `toggleSpotDusting` inner object); supports `expires_after`.

### New Info methods

- `Info#gossip_priority_auction_status` — returns the current `gossipPriorityAuctionStatus`.

### Tests

- New integration scripts `scripts/test_18_user_portfolio_margin.rb` and `scripts/test_19_spot_user.rb` wired into `test_all.rb` (not yet in `test_automated.rb`).

## [1.5.0] - 2026-05-08

### New Exchange actions

- `Exchange#multi_sig(multi_sig_user:, inner_action:, signatures:, nonce:, vault_address:)` — wraps any inner action with N pre-collected co-signer signatures and submits via the user-signed multi-sig envelope. Adds `MULTI_SIG_TYPES` (first EIP-712 type using `bytes32`).
- `Exchange#create_vault(name:, description:, initial_usd:, ...)` — L1 action that creates a new vault with the calling wallet as leader. Float-USD scaled to integer micro-USD via `float_to_usd_int`.

### New signing primitives

- `Signing::MultiSig` module with `build_envelope`, `envelope_action_hash`, `sign_as_co_signer_l1` (for L1 inner actions, phantom-agent flow), and `sign_as_co_signer_user_signed` (enriches the inner action's typed-data spec with `payloadMultiSigUser` + `outerSigner` fields). Co-signature collection remains the caller's responsibility.
- `Signer.compute_action_hash` exposed as a public class method (refactored out of `construct_phantom_agent` for reuse from multi-sig).

### Tests

- Fixture-based byte-parity specs against Python `eth_account` 0.13.7 + `msgpack` 1.1.2 covering: outer multi-sig signature with no co-signers, outer + L1 co-signer signatures over an order action, and a user-signed co-signer signature over a sendAsset action.

## [1.4.0] - 2026-05-05

### New Exchange actions

- `Exchange#send_to_evm_with_data(destination:, token:, amount:, data:, ...)` — user-signed; transfers Core assets to HyperEVM with arbitrary calldata for `ICoreReceiveWithData` contracts. Adds `SEND_TO_EVM_WITH_DATA_TYPES` (first user-signed action using `bytes`). Includes signature-parity regression specs against captured `eth_account` fixtures to lock down eth gem's `bytes` handling.
- `Exchange#agent_send_asset(...)` — agent-signed counterpart to `send_asset` (destination must equal the agent's principal).
- `Exchange#hip3_liquidator_transfer(dex:, usdc:, to_dex:)` — deposit/withdraw to an HIP-3 DEX backstop in 1e-6 quote-token units.
- `Exchange#borrow_lend(token:, action:, amount:, is_isolated:)` — HIP-2 supply/withdraw/repay/borrow (L1 action). Companion to the four HIP-2 info methods. `amount` is nullable for full-position ops.
- `Exchange#sub_account_modify(sub_account_user:, name:)` — rename a sub-account (L1 action).
- `Exchange#link_staking_user(staking_user:, ...)` — link staking + trading accounts for fee discount (user-signed EIP-712). Adds `LINK_STAKING_USER_TYPES`.

## [1.3.0] - 2026-04-30

### New transport

- Explorer RPC connection (`rpc.hyperliquid.xyz` / `rpc.hyperliquid-testnet.xyz`, endpoint `/explorer`). `Client` gains optional `explorer_base_url:` and `target: :explorer` routing, with a lazily-built second Faraday connection sharing the default retry/timeout config. The SDK wires this up automatically based on `testnet:`.
- New `Hyperliquid::ConfigurationError` raised when `target: :explorer` is used on a client constructed without an explorer URL.

### New Info endpoints

- `Info#tx_details(hash)` — explorer `txDetails` lookup
- `Info#user_details(user)` — explorer `userDetails` lookup

### New Exchange actions

- `Exchange#claim_rewards` — L1 `claimRewards`
- `Exchange#set_display_name(display_name:)` — L1 `setDisplayName` (max 20 chars; `""` clears)
- `Exchange#register_referrer(code:)` — L1 `registerReferrer`
- `Exchange#top_up_isolated_only_margin(coin:, leverage:, vault_address:)` — L1 `topUpIsolatedOnlyMargin`
- `Exchange#vault_modify(vault_address:, allow_deposits:, always_close_on_withdraw:)` — L1 `vaultModify`
- `Exchange#vault_distribute(vault_address:, usd:)` — L1 `vaultDistribute`

## [1.2.0] - 2026-04-27

### New Info endpoints

- HIP-2 borrow/lend: `Info#borrow_lend_user_state`, `Info#borrow_lend_reserve_state`, `Info#all_borrow_lend_reserve_states`, `Info#user_borrow_lend_interest`
- Perp metadata: `Info#perp_annotation`, `Info#perp_concise_annotations`, `Info#perp_categories`, `Info#outcome_meta`, `Info#aligned_quote_token_info`
- Builders / perp dexs: `Info#approved_builders`, `Info#all_perp_metas`, `Info#perp_dex_status`
- TWAP / web / sub-accounts: `Info#user_twap_slice_fills_by_time`, `Info#web_data2`, `Info#sub_accounts2`, `Info#twap_history`
- Margin / vaults: `Info#margin_table`, `Info#leading_vaults`
- Validator / network: `Info#validator_l1_votes`, `Info#gossip_root_ips`, `Info#legal_check`

### New Exchange actions

- `Exchange#user_set_abstraction(user:, abstraction:)` — user-signed `userSetAbstraction` (new `USER_SET_ABSTRACTION_TYPES` EIP-712 schema)
- `Exchange#agent_set_abstraction(abstraction:, vault_address:)` — L1 `agentSetAbstraction`
- `Exchange#gossip_priority_bid(slot_id:, ip:, max_gas:, vault_address:)` — L1 `gossipPriorityBid`
- `Exchange#convert_to_multi_sig_user(authorized_users:, threshold:)` — user-signed action (new `CONVERT_TO_MULTI_SIG_USER_TYPES` EIP-712 schema)
- `Exchange#expires_after=` — writer to set the global L1 expiration timestamp for subsequent actions
- `Exchange#use_big_blocks(enable:)` — `evmUserModify` action
- `Exchange#noop(nonce: nil, vault_address: nil)` — L1 noop, useful for burning a specific nonce slot

## [1.1.0] - 2026-04-24

### New Info endpoints

- `Info#validator_summaries` — validator status/stake summaries
- `Info#exchange_status` — exchange-wide status
- `Info#max_market_order_ntls` — per-coin max market order notionals
- `Info#pre_transfer_check` — pre-flight checks for transfers
- `Info#vip?` — VIP status lookup
- `Info#liquidatable` — open positions flagged liquidatable
- `Info#recent_trades(coin)` — recent trades feed
- `Info#block_details(height)` — block detail lookup by height
- `Info#user_abstraction` — account abstraction state (unifiedAccount, portfolioMargin, dexAbstraction, etc.)
- `Info#vault_summaries` — vaults less than 2 hours old
- `Info#user_fills_by_time` now accepts `aggregate_by_time` and `reversed` kwargs (matches upstream Python/TS SDKs)

### Fixes

- Fix `TypeError` in `dump_status`/`check_result` when `response.data` is a String (e.g. `usdClassTransfer`, `approveBuilderFee` style actions)

## [1.0.2] - 2026-02-05

- Lower minimum Ruby requirement to 3.3 and align RuboCop target
- Expand CI matrix to Ruby 3.3, 3.4, and 4.0
- Bump `ws_lite` dependency to `~> 1.0.1`

## [1.0.1] - 2026-02-03

- Minor refactors to reduce method complexity

## [1.0.0] - 2026-02-03

### WebSocket Support

- Add real-time WebSocket client (`Hyperliquid::WS::Client`) with managed connection
  - Three-thread architecture: read thread, dispatch thread, ping thread
  - Automatic reconnection with exponential backoff (1s, 2s, 4s, ..., 30s cap)
  - Heartbeat ping every 50 seconds to keep connection alive
  - Bounded message queue (1024) with overflow detection
  - Lifecycle callbacks: `on(:open)`, `on(:close)`, `on(:error)`

- Add 9 WebSocket subscription channels
  - `allMids` — mid prices for all coins
  - `l2Book` — level 2 order book updates
  - `trades` — trade feed for a coin
  - `bbo` — best bid/offer for a coin
  - `candle` — candlestick updates
  - `orderUpdates` — order status changes for a user
  - `userEvents` — all events for a user (fills, liquidations, etc.)
  - `userFills` — fill updates for a user
  - `userFundings` — funding payments for a user

### HIP-3 Support

- Add HIP-3 DEX abstraction Exchange actions
  - `user_dex_abstraction` — enable/disable DEX abstraction for automatic collateral transfers (user-signed)
  - `agent_enable_dex_abstraction` — enable DEX abstraction via agent (L1 action, enable only)
- Add full HIP-3 trading support
  - Lazy loading of HIP-3 dex asset metadata when trading prefixed coins (e.g., `xyz:GOLD`)
  - Correct HIP-3 asset ID calculation: `100000 + perp_dex_index * 10000 + index_in_meta`
  - `market_order` and `market_close` automatically use dex-specific price endpoints
- Add `dex:` parameter to `all_mids` Info endpoint for HIP-3 perp dex prices

### Info API

- Add 3 more Info endpoints
  - `extra_agents` — get authorized agent addresses for a user
  - `user_to_multi_sig_signers` — get multi-sig signer mappings for a user
  - `user_dex_abstraction` — get dex abstraction config for a user

## [0.7.0] - 2026-01-30

- Add agent, builder & delegation actions to Exchange API
  - `approve_agent` — authorize an agent wallet to trade on behalf of the account
  - `approve_builder_fee` — approve a builder fee rate for a builder address
  - `token_delegate` — delegate or undelegate HYPE tokens to a validator
- Add builder fee support on order placement
  - Optional `builder:` parameter on `order`, `bulk_orders`, `market_order`, `market_close`
- Add EIP-712 type definitions for `ApproveAgent`, `ApproveBuilderFee`, and `TokenDelegate`

## [0.6.0] - 2026-01-28

- Add transfers and account management to Exchange API
  - USD transfers: `usd_send`, `usd_class_transfer`, `withdraw_from_bridge`
  - Spot transfers: `spot_send`, `send_asset`
  - Sub-accounts: `create_sub_account`, `sub_account_transfer`, `sub_account_spot_transfer`
  - Vaults: `vault_transfer`
  - Referrals: `set_referrer`
- Add user-signed action signing (`sign_user_signed_action`) for EIP-712 typed data with `HyperliquidSignTransaction` domain
- Add Python SDK parity test vectors for `usd_send`, `withdraw_from_bridge`, `create_sub_account`, and `sub_account_transfer`
- Reorganize integration tests into individual scripts under `scripts/` for easier debugging

## [0.5.0] - 2026-01-28

- Add core trading features to Exchange API
  - Order modification: `modify_order`, `batch_modify`
  - Position management: `update_leverage`, `update_isolated_margin`, `market_close`
  - Dead man's switch: `schedule_cancel`
- Add `market_close` helper for closing positions at market price with auto-detection of size and direction
- Add integration tests for leverage updates, order modification, and market close
- Add GitHub Release workflow (`.github/workflows/release.yml`)

## [0.4.1] - 2026-01-28

- Reorganize documentation for improved readability
  - Streamline README with basic setup and links to detailed docs
  - Add `docs/API.md` with complete method reference
  - Add `docs/EXAMPLES.md` with Info and Exchange code examples
  - Add `docs/CONFIGURATION.md` with SDK options and retry settings
  - Add `docs/ERRORS.md` with error handling guide
  - Add `docs/DEVELOPMENT.md` with setup and testing instructions

## [0.4.0] - 2026-01-27

- Add Exchange API for authenticated write operations (trading)
  - Order placement: `order`, `bulk_orders`, `market_order`
  - Order cancellation: `cancel`, `cancel_by_cloid`, `bulk_cancel`, `bulk_cancel_by_cloid`
  - Trigger orders (stop loss / take profit) support
  - Vault trading support via optional `vault_address` parameter
  - Order expiration support via `expires_after` parameter
- Add EIP-712 signing infrastructure matching official Python SDK
  - Phantom agent signing scheme
  - Full parity with Python SDK signature generation
- Add new dependencies: `eth` (~> 0.5), `msgpack` (~> 1.7)
- SDK now accepts optional `private_key` and `expires_after` parameters

## [0.3.0] - 2025-09-24

- Full parity with all Hyperliquid Info APIs
  - All Info APIs implemented
  - Code, tests, and docs reflect structure of official Hyperliquid API documentation

## [0.2.0] - 2025-09-24

- Add info endpoints for user spot data

## [0.1.1] - 2025-09-23

- Fixed retry logic, make retry logic disabled by default

## [0.1.0] - 2025-08-21

- Initial release which includes info endpoints for market and user perps data
