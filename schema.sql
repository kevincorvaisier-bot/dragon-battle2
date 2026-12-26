-- Dragon Battle – Card Arena : schéma initial PostgreSQL/Supabase
create extension if not exists pgcrypto;

create type public.card_rarity as enum ('commune','rare','epique','legendaire','secrete');
create type public.match_status as enum ('waiting','active','finished','cancelled');

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text unique not null,
  account_level int not null default 1 check (account_level between 1 and 100),
  account_xp bigint not null default 0 check (account_xp >= 0),
  coins bigint not null default 0 check (coins >= 0),
  created_at timestamptz not null default now()
);

create table public.cards (
  id text primary key,
  franchise text not null check (franchise in ('DBZ','OAV_DBZ','GT','SUPER')),
  saga text not null,
  character_name text not null,
  form_name text not null default 'Base',
  rarity public.card_rarity not null,
  base_hp int not null check (base_hp > 0),
  power int not null check (power >= 0),
  defense int not null check (defense >= 0),
  ki int not null check (ki >= 0),
  speed int not null check (speed >= 0),
  crit_rate numeric(5,2) not null default 0 check (crit_rate between 0 and 100),
  is_premium boolean not null default false,
  image_path text,
  unique(franchise, character_name, form_name)
);

create table public.card_attacks (
  id uuid primary key default gen_random_uuid(),
  card_id text not null references public.cards(id) on delete cascade,
  slot smallint not null check (slot between 1 and 4),
  name text not null,
  attack_type text not null check (attack_type in ('normal','special','powerful','ultimate')),
  ki_cost int not null default 0 check (ki_cost >= 0),
  base_damage int not null check (base_damage >= 0),
  effect jsonb not null default '{}'::jsonb,
  unique(card_id, slot)
);

create table public.player_cards (
  id uuid primary key default gen_random_uuid(),
  player_id uuid not null references public.profiles(id) on delete cascade,
  card_id text not null references public.cards(id),
  level int not null default 1 check (level between 1 and 100),
  xp bigint not null default 0 check (xp >= 0),
  fatigue int not null default 0 check (fatigue between 0 and 100),
  obtained_at timestamptz not null default now()
);

create table public.teams (
  id uuid primary key default gen_random_uuid(),
  player_id uuid not null references public.profiles(id) on delete cascade,
  name text not null,
  created_at timestamptz not null default now()
);

create table public.team_members (
  team_id uuid not null references public.teams(id) on delete cascade,
  player_card_id uuid not null references public.player_cards(id) on delete cascade,
  position smallint not null check (position between 1 and 5),
  primary key(team_id, position),
  unique(team_id, player_card_id)
);

create table public.matches (
  id uuid primary key default gen_random_uuid(),
  player_one uuid not null references public.profiles(id),
  player_two uuid references public.profiles(id),
  status public.match_status not null default 'waiting',
  current_player uuid references public.profiles(id),
  turn_deadline timestamptz,
  state jsonb not null default '{}'::jsonb,
  winner uuid references public.profiles(id),
  created_at timestamptz not null default now(),
  finished_at timestamptz,
  check (player_two is null or player_two <> player_one)
);

create table public.match_actions (
  id uuid primary key default gen_random_uuid(),
  match_id uuid not null references public.matches(id) on delete cascade,
  player_id uuid not null references public.profiles(id),
  turn_number int not null,
  action text not null check (action in ('attack','dodge','defend','counter','breathe')),
  attack_slot smallint check (attack_slot between 1 and 4),
  created_at timestamptz not null default now(),
  unique(match_id, turn_number, player_id)
);

create table public.match_queue (
  player_id uuid primary key references public.profiles(id) on delete cascade,
  account_level int not null,
  team_power int not null,
  queued_at timestamptz not null default now()
);

create index player_cards_owner_idx on public.player_cards(player_id);
create index matches_players_idx on public.matches(player_one, player_two);
create index match_queue_search_idx on public.match_queue(account_level, queued_at);

-- Crée le profil lors de l'inscription. Le nom d'utilisateur doit être fourni
-- dans user_metadata.username par l'écran d'inscription final.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles(id, username)
  values (
    new.id,
    coalesce(nullif(new.raw_user_meta_data->>'username',''),
      'joueur_' || substr(new.id::text,1,8))
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
for each row execute procedure public.handle_new_user();

alter table public.profiles enable row level security;
alter table public.cards enable row level security;
alter table public.card_attacks enable row level security;
alter table public.player_cards enable row level security;
alter table public.teams enable row level security;
alter table public.team_members enable row level security;
alter table public.matches enable row level security;
alter table public.match_actions enable row level security;
alter table public.match_queue enable row level security;

create policy "profiles readable" on public.profiles for select to authenticated using (true);
create policy "profile owner update" on public.profiles for update to authenticated using (auth.uid() = id) with check (auth.uid() = id);
create policy "cards readable" on public.cards for select to authenticated using (true);
create policy "attacks readable" on public.card_attacks for select to authenticated using (true);
create policy "own cards readable" on public.player_cards for select to authenticated using (auth.uid() = player_id);
create policy "own teams readable" on public.teams for select to authenticated using (auth.uid() = player_id);
-- Création de team réservée aux comptes niveau 10 minimum.
create policy "own teams insert level 10" on public.teams for insert to authenticated
with check (
  auth.uid() = player_id
  and exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.account_level >= 10
  )
);
create policy "own teams update" on public.teams for update to authenticated using (auth.uid() = player_id) with check (auth.uid() = player_id);
create policy "team members readable through owner" on public.team_members for select to authenticated
using (exists(select 1 from public.teams t where t.id=team_id and t.player_id=auth.uid()));
create policy "match participants readable" on public.matches for select to authenticated
using (auth.uid() = player_one or auth.uid() = player_two);
create policy "own queue readable" on public.match_queue for select to authenticated using (auth.uid() = player_id);

-- Important : aucune politique client d'écriture sur player_cards, matches,
-- match_actions ou match_queue. Ces opérations doivent passer par des fonctions
-- serveur vérifiant les règles de jeu et l'identité des joueurs.


-- Échanges de cartes entre membres d'une même team.
create type public.trade_status as enum ('pending','accepted','rejected','cancelled','expired');

create table public.card_trades (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  proposer_id uuid not null references public.profiles(id),
  recipient_id uuid not null references public.profiles(id),
  status public.trade_status not null default 'pending',
  proposer_confirmed boolean not null default false,
  recipient_confirmed boolean not null default false,
  expires_at timestamptz not null default (now() + interval '24 hours'),
  created_at timestamptz not null default now(),
  completed_at timestamptz,
  check (proposer_id <> recipient_id)
);

create table public.card_trade_items (
  trade_id uuid not null references public.card_trades(id) on delete cascade,
  owner_id uuid not null references public.profiles(id),
  player_card_id uuid not null references public.player_cards(id),
  primary key (trade_id, player_card_id)
);

alter table public.card_trades enable row level security;
alter table public.card_trade_items enable row level security;

-- Les participants peuvent consulter leurs échanges. Les écritures et transferts
-- doivent passer par des fonctions serveur transactionnelles, jamais par le client.
create policy "trade participants readable" on public.card_trades for select to authenticated
using (auth.uid() = proposer_id or auth.uid() = recipient_id);

create policy "trade items readable by participants" on public.card_trade_items for select to authenticated
using (exists (
  select 1 from public.card_trades t
  where t.id = trade_id
    and (auth.uid() = t.proposer_id or auth.uid() = t.recipient_id)
));

-- Aucune politique client d'INSERT/UPDATE/DELETE sur les échanges ou leurs objets.
-- Une Edge Function/RPC sécurisée devra vérifier :
-- 1) les deux joueurs sont membres de la même team active ;
-- 2) chaque carte appartient bien à la personne qui la propose ;
-- 3) aucune carte n'est déjà engagée dans un autre échange ;
-- 4) les deux joueurs confirment l'offre exacte ;
-- 5) l'échange est finalisé dans une seule transaction atomique ;
-- 6) les cartes premium/événement non échangeables restent bloquées selon leur règle.

-- Apple in-app purchase ledger. Only trusted server functions may write rows.
-- The Edge Function must verify Apple's signed transaction before inserting
-- this row and granting the associated product in the same DB transaction.
create table public.iap_transactions (
  id uuid primary key default gen_random_uuid(),
  player_id uuid not null references public.profiles(id) on delete cascade,
  platform text not null check (platform in ('apple','google')),
  transaction_id text not null,
  original_transaction_id text,
  product_id text not null,
  environment text not null check (environment in ('Sandbox','Production','unknown')),
  verified_at timestamptz not null default now(),
  unique(platform, transaction_id)
);
alter table public.iap_transactions enable row level security;
create policy "players read own purchase history" on public.iap_transactions
  for select to authenticated using (auth.uid() = player_id);
-- Intentionally no INSERT/UPDATE/DELETE policy for authenticated clients.
