-- ALPHA AGUA 02 · Who actually holds Agua (Ethereum + Monad), and how much of it is organic?
-- Current balance of every holder of the Agua share token on both chains, valued at today's
-- share price, labelled by type. The share token is a LayerZero OFT (burn on one chain, mint on
-- the other), so summing both chains never double counts.
-- Share price comes from the validated daily TVL query (query_9169491, latest row).

with moves as (
  select 'ethereum' as chain, "to" as holder,  cast(value as double) / 1e18 as d, evt_block_time as t
  from erc20_ethereum.evt_transfer where contract_address = 0xa98b4a70e17e55045cde4972b95bc2e8cec22a0f
  union all
  select 'ethereum', "from", -cast(value as double) / 1e18, evt_block_time
  from erc20_ethereum.evt_transfer where contract_address = 0xa98b4a70e17e55045cde4972b95bc2e8cec22a0f
  union all
  select 'monad', "to", cast(value as double) / 1e18, evt_block_time
  from erc20_monad.evt_transfer where contract_address = 0x2abc42250154752273a4560e875c858623f83ecc
  union all
  select 'monad', "from", -cast(value as double) / 1e18, evt_block_time
  from erc20_monad.evt_transfer where contract_address = 0x2abc42250154752273a4560e875c858623f83ecc
),

bal as (
  select chain, holder, sum(d) as shares, min(t) as first_in, max(t) as last_move
  from moves
  where holder <> 0x0000000000000000000000000000000000000000
  group by 1, 2
  having sum(d) > 0.000001
),

price as (select share_price from query_9169491 order by day desc limit 1),

contracts as (
  select 'ethereum' as chain, address from ethereum.creation_traces
  where address in (select holder from bal where chain = 'ethereum')
  union all
  select 'monad', address from monad.creation_traces
  where address in (select holder from bal where chain = 'monad')
)

select b.chain,
       b.holder,
       case
         when b.holder = 0x3063C5907FAa10c01B242181Aa689bEb23D2BD65 then 'Reservoir liquidity wallet'
         when b.holder = 0x086eb9C2B14dD657ae77D07dF9115A2F946CE327 then 'Agua allocator'
         when b.holder = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb then 'Morpho Blue (posted as collateral)'
         when c.address is not null then 'contract (check: lending venue / safe / smart wallet)'
         else 'wallet (EOA)'
       end                                                   as label,
       round(b.shares, 2)                                    as shares,
       round(b.shares * p.share_price)                       as usd,
       round(b.shares / sum(b.shares) over (), 4)            as share_of_supply,
       b.first_in,
       b.last_move
from bal b
cross join price p
left join contracts c on c.chain = b.chain and c.address = b.holder
order by usd desc
