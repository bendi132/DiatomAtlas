-- =====================================================================
--  DiatomAtlas – Supabase teljes adatbázis-beállítás
--  Másold be a Supabase "SQL Editor"-ba és futtasd (Run).
--  A szkript újra is futtatható (idempotens): meglévő adatot nem töröl.
--
--  Tartalom:
--    0. Bővítmények
--    1. Táblák (genera, species, taxonomic_classifications, ecological_data,
--       distribution_records, species_images, species_3d_models,
--       species_references, contributors)
--    2. Indexek, kényszerek, triggerek (keresőszöveg, updated_at, név)
--    3. Nézetek és RPC függvények (katalógus, statisztika, profil)
--    4. Row Level Security (olvasás: mindenki, írás: csak adminisztrátor)
--    5. Storage bucketek és szabályok
--    6. Demonstrációs példaadatok (data_status = 'demo')
--    7. Az első adminisztrátor kijelölése (lásd a szakasz végén!)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0. Bővítmények
-- ---------------------------------------------------------------------
create schema if not exists extensions;
create extension if not exists pg_trgm  with schema extensions;
create extension if not exists unaccent with schema extensions;
grant usage on schema extensions to anon, authenticated;

-- ---------------------------------------------------------------------
-- 1. Táblák
-- ---------------------------------------------------------------------

-- 1.1 Közreműködők / adminisztrátorok (kapcsolat a Supabase Auth felhasználókkal)
create table if not exists public.contributors (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null unique references auth.users(id) on delete cascade,
  display_name  text not null,
  institution   text,
  role          text not null default 'contributor' check (role in ('admin','contributor')),
  created_at    timestamptz not null default now()
);

-- Adminisztrátor-ellenőrzés (security definer: az RLS rekurziót elkerüli)
create or replace function public.is_admin()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.contributors c
    where c.user_id = auth.uid() and c.role = 'admin'
  );
$$;
revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to anon, authenticated;

-- 1.2 Nemzetségek (a taxonómiai hierarchia magasabb szintjei itt vannak)
create table if not exists public.genera (
  id                          uuid primary key default gen_random_uuid(),
  name                        text not null check (length(btrim(name)) > 0),
  kingdom                     text not null default 'Chromista',
  phylum                      text not null default 'Bacillariophyta',
  class_name                  text,
  order_name                  text,
  family                      text,
  author                      text,
  synonyms                    text[] not null default '{}',
  description                 text,
  taxonomic_notes             text,
  representative_image_path   text,            -- diatom-images bucketbeli útvonal
  data_status                 text not null default 'user_contributed'
                              check (data_status in ('demo','user_contributed','verified')),
  created_by                  uuid references auth.users(id) on delete set null default auth.uid(),
  created_at                  timestamptz not null default now(),
  updated_at                  timestamptz not null default now()
);
create unique index if not exists genera_name_uidx on public.genera (lower(name));
create index if not exists genera_family_idx on public.genera (family);
create index if not exists genera_order_idx  on public.genera (order_name);
create index if not exists genera_name_trgm  on public.genera using gin (name extensions.gin_trgm_ops);

-- 1.3 Fajok
create table if not exists public.species (
  id               uuid primary key default gen_random_uuid(),
  genus_id         uuid not null references public.genera(id) on delete restrict,
  epithet          text not null check (length(btrim(epithet)) > 0),
  scientific_name  text not null default '',      -- trigger tölti ki: "Genus epithet"
  author           text,                          -- a fajnév szerzője
  synonyms         text[] not null default '{}',
  taxonomic_notes  text,
  description      text,
  data_status      text not null default 'user_contributed'
                   check (data_status in ('demo','user_contributed','verified')),
  search_text      text not null default '',      -- trigger tartja karban (kisbetűs, ékezet nélkül)
  created_by       uuid references auth.users(id) on delete set null default auth.uid(),
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);
create unique index if not exists species_genus_epithet_uidx on public.species (genus_id, lower(epithet));
create index if not exists species_genus_idx        on public.species (genus_id);
create index if not exists species_created_idx      on public.species (created_at desc);
create index if not exists species_name_idx         on public.species (scientific_name);
create index if not exists species_name_trgm        on public.species using gin (scientific_name extensions.gin_trgm_ops);
create index if not exists species_search_trgm      on public.species using gin (search_text extensions.gin_trgm_ops);

-- 1.4 Morfológiai / taxonómiai osztályozás (fajonként egy sor)
create table if not exists public.taxonomic_classifications (
  species_id            uuid primary key references public.species(id) on delete cascade,
  morph_group           text not null default 'unknown' check (morph_group in ('pennate','centric','unknown')),
  raphe_type            text check (raphe_type in ('raphid','araphid','biraphid','monoraphid')),
  symmetry              text check (symmetry in ('bilateral','isopolar','heteropolar','radial','asymmetric')),
  valve_shape           text,
  raphe_present         boolean,                  -- NULL = ismeretlen
  apical_axis           text,
  striae_description    text,
  striae_density_min    numeric(6,2) check (striae_density_min >= 0),   -- / 10 µm
  striae_density_max    numeric(6,2) check (striae_density_max >= 0),
  length_min            numeric(9,2) check (length_min >= 0),           -- µm
  length_max            numeric(9,2) check (length_max >= 0),
  width_min             numeric(9,2) check (width_min >= 0),            -- µm
  width_max             numeric(9,2) check (width_max >= 0),
  chloroplast_description text,
  notes                 text,
  extra                 jsonb not null default '{}'::jsonb,
  updated_at            timestamptz not null default now(),
  check (raphe_type is null or morph_group = 'pennate'),
  check (length_min is null or length_max is null or length_min <= length_max),
  check (width_min  is null or width_max  is null or width_min  <= width_max),
  check (striae_density_min is null or striae_density_max is null or striae_density_min <= striae_density_max)
);
create index if not exists tc_morph_idx  on public.taxonomic_classifications (morph_group);
create index if not exists tc_raphe_idx  on public.taxonomic_classifications (raphe_type);

-- 1.5 Ökológiai adatok (fajonként egy sor; az ismeretlen érték NULL / 'unknown')
create table if not exists public.ecological_data (
  species_id              uuid primary key references public.species(id) on delete cascade,
  habitat_types           text[] not null default '{}'
                          check (habitat_types <@ array['freshwater','marine','brackish','terrestrial']::text[]),
  environments            text[] not null default '{}'
                          check (environments <@ array['lakes','rivers','streams','springs','ponds','wetlands','other']::text[]),
  trophic                 text not null default 'unknown'
                          check (trophic in ('oligotrophic','mesotrophic','eutrophic','hypertrophic','unknown')),
  ph_min                  numeric(4,2) check (ph_min between 0 and 14),
  ph_max                  numeric(4,2) check (ph_max between 0 and 14),
  ph_preference           text,
  conductivity_preference text,
  temperature_preference  text,
  salinity_preference     text,
  substrate_preference    text,
  geographic_distribution text,
  european_distribution   text,
  hungarian_occurrence    text,
  indicator_value         text,
  pollution_tolerance     text,
  rarity                  text not null default 'unknown'
                          check (rarity in ('very_common','common','occasional','rare','very_rare','unknown')),
  data_source             text,
  notes                   text,
  extra                   jsonb not null default '{}'::jsonb,
  updated_at              timestamptz not null default now(),
  check (ph_min is null or ph_max is null or ph_min <= ph_max)
);
create index if not exists eco_habitat_gin on public.ecological_data using gin (habitat_types);
create index if not exists eco_env_gin     on public.ecological_data using gin (environments);
create index if not exists eco_trophic_idx on public.ecological_data (trophic);
create index if not exists eco_rarity_idx  on public.ecological_data (rarity);

create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

-- 1.5b Morfológiai leírás (szabad szöveg) – meglévő adatbázison is lefut
alter table public.taxonomic_classifications add column if not exists morphology_description text;

-- 1.5c Mérhető ökológiai paraméterek: optimum + tolerancia-tartomány (min–max).
--      A tolerancia szélessége (tol_width) automatikusan számolódik; ebből lesz a
--      szűkebb/szélesebb (érzékeny/toleráns) besorolás és a szűrés.
create table if not exists public.ecological_parameters (
  id          uuid primary key default gen_random_uuid(),
  species_id  uuid not null references public.species(id) on delete cascade,
  parameter   text not null check (parameter in ('ph','conductivity','temperature','salinity')),
  optimum     numeric(12,3),
  tol_min     numeric(12,3),
  tol_max     numeric(12,3),
  tol_width   numeric(12,3) generated always as (tol_max - tol_min) stored,
  data_source text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (species_id, parameter),
  check (tol_min is null or tol_max is null or tol_min <= tol_max),
  check (optimum is null or ((tol_min is null or optimum >= tol_min) and (tol_max is null or optimum <= tol_max))),
  check (parameter <> 'ph' or (coalesce(optimum, 7) between 0 and 14 and coalesce(tol_min, 7) between 0 and 14 and coalesce(tol_max, 7) between 0 and 14))
);
create index if not exists ecop_species_idx on public.ecological_parameters (species_id);
drop trigger if exists trg_ecop_touch on public.ecological_parameters;
create trigger trg_ecop_touch before update on public.ecological_parameters
  for each row execute function public.touch_updated_at();

-- 1.6 Elterjedési rekordok (fajonként több)
create table if not exists public.distribution_records (
  id           uuid primary key default gen_random_uuid(),
  species_id   uuid not null references public.species(id) on delete cascade,
  scope        text not null default 'other' check (scope in ('global','europe','hungary','other')),
  country      text,
  region       text,
  locality     text,
  water_body   text,
  latitude     numeric(9,6) check (latitude between -90 and 90),
  longitude    numeric(9,6) check (longitude between -180 and 180),
  observed_year int check (observed_year between 1700 and 2200),
  notes        text,
  source       text,
  data_status  text not null default 'user_contributed'
               check (data_status in ('demo','user_contributed','verified')),
  created_at   timestamptz not null default now()
);
create index if not exists dist_species_idx on public.distribution_records (species_id);
create index if not exists dist_scope_idx   on public.distribution_records (scope);

-- 1.7 Fényképek (a fájlok a Storage-ban vannak, itt csak metaadat + útvonal)
create table if not exists public.species_images (
  id               uuid primary key default gen_random_uuid(),
  species_id       uuid not null references public.species(id) on delete cascade,
  title            text not null,
  image_type       text not null default 'light_microscopy'
                   check (image_type in ('light_microscopy','sem','tem','other')),
  view_type        text not null default 'valve'
                   check (view_type in ('valve','girdle','other')),
  magnification    text,
  microscope_type  text,
  scale_bar_info   text,
  photographer     text,
  acquired_on      date,
  description      text,
  attribution      text,
  storage_path     text not null,                -- diatom-images/{species_id}/{fájlnév}
  thumb_path       text,                         -- diatom-images/{species_id}/thumbs/{fájlnév}
  mime_type        text,
  file_size_bytes  bigint,
  thumb_size_bytes bigint,
  width_px         int,
  height_px        int,
  is_primary       boolean not null default false,
  sort_order       int not null default 0,
  data_status      text not null default 'user_contributed'
                   check (data_status in ('demo','user_contributed','verified')),
  uploaded_by      uuid references auth.users(id) on delete set null default auth.uid(),
  created_at       timestamptz not null default now()
);
create index if not exists img_species_idx on public.species_images (species_id, is_primary desc, sort_order, created_at);

-- 1.8 3D modellek
create table if not exists public.species_3d_models (
  id               uuid primary key default gen_random_uuid(),
  species_id       uuid not null references public.species(id) on delete cascade,
  title            text not null,
  description      text,
  attribution      text,
  format           text not null check (format in ('stl','obj')),
  storage_path     text not null,                -- diatom-3d-models/{species_id}/{fájlnév}
  file_size_bytes  bigint,
  data_status      text not null default 'user_contributed'
                   check (data_status in ('demo','user_contributed','verified')),
  uploaded_by      uuid references auth.users(id) on delete set null default auth.uid(),
  created_at       timestamptz not null default now()
);
create index if not exists model_species_idx on public.species_3d_models (species_id, created_at);

-- 1.9 Szakirodalmi hivatkozások
create table if not exists public.species_references (
  id           uuid primary key default gen_random_uuid(),
  species_id   uuid not null references public.species(id) on delete cascade,
  citation     text not null,
  authors      text,
  ref_year     int check (ref_year between 1700 and 2200),
  title        text,
  source       text,                              -- folyóirat / könyv / adatbázis
  doi          text,
  url          text,
  ref_type     text not null default 'article'
               check (ref_type in ('article','book','checklist','web','other')),
  notes        text,
  sort_order   int not null default 0,
  created_at   timestamptz not null default now()
);
create index if not exists ref_species_idx on public.species_references (species_id, sort_order);

-- ---------------------------------------------------------------------
-- 2. Triggerek
-- ---------------------------------------------------------------------

-- 2.1 updated_at karbantartás
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists trg_genera_touch on public.genera;
create trigger trg_genera_touch before update on public.genera
  for each row execute function public.touch_updated_at();
drop trigger if exists trg_species_touch on public.species;
create trigger trg_species_touch before update on public.species
  for each row execute function public.touch_updated_at();
drop trigger if exists trg_tc_touch on public.taxonomic_classifications;
create trigger trg_tc_touch before update on public.taxonomic_classifications
  for each row execute function public.touch_updated_at();
drop trigger if exists trg_eco_touch on public.ecological_data;
create trigger trg_eco_touch before update on public.ecological_data
  for each row execute function public.touch_updated_at();

-- 2.2 Tudományos név: "Nemzetség epitheton"
create or replace function public.set_species_name()
returns trigger language plpgsql
set search_path = public
as $$
declare g text;
begin
  select name into g from public.genera where id = new.genus_id;
  new.epithet := btrim(new.epithet);
  new.scientific_name := g || ' ' || new.epithet;
  return new;
end $$;

drop trigger if exists trg_species_name on public.species;
create trigger trg_species_name before insert or update of genus_id, epithet on public.species
  for each row execute function public.set_species_name();

-- 2.3 Keresőszöveg (kisbetűs, ékezetmentes) – gyors, indexelt kereséshez
create or replace function public.build_species_search_text(p_species uuid)
returns text
language sql stable
set search_path = public, extensions
as $$
  select lower(extensions.unaccent(concat_ws(' ',
      s.scientific_name, s.epithet, s.author, array_to_string(s.synonyms, ' '),
      g.name, g.family, g.order_name, g.class_name, array_to_string(g.synonyms, ' '),
      tc.morph_group, tc.raphe_type, tc.symmetry, tc.valve_shape,
      array_to_string(e.habitat_types, ' '), array_to_string(e.environments, ' '),
      e.trophic, e.rarity, e.pollution_tolerance, e.substrate_preference,
      e.geographic_distribution, e.hungarian_occurrence,
      s.data_status)))
  from public.species s
  join public.genera g on g.id = s.genus_id
  left join public.taxonomic_classifications tc on tc.species_id = s.id
  left join public.ecological_data e on e.species_id = s.id
  where s.id = p_species;
$$;

create or replace function public.refresh_species_search(p_species uuid)
returns void language plpgsql
set search_path = public, extensions
as $$
begin
  update public.species
     set search_text = coalesce(public.build_species_search_text(p_species), '')
   where id = p_species;
end $$;

create or replace function public.trg_species_search()
returns trigger language plpgsql
set search_path = public, extensions
as $$
begin
  perform public.refresh_species_search(new.id);
  return null;
end $$;

drop trigger if exists trg_species_search on public.species;
create trigger trg_species_search
  after insert or update of genus_id, epithet, author, synonyms, data_status on public.species
  for each row execute function public.trg_species_search();

create or replace function public.trg_child_search()
returns trigger language plpgsql
set search_path = public, extensions
as $$
begin
  if tg_op = 'DELETE' then
    perform public.refresh_species_search(old.species_id);
  else
    perform public.refresh_species_search(new.species_id);
  end if;
  return null;
end $$;

drop trigger if exists trg_tc_search on public.taxonomic_classifications;
create trigger trg_tc_search after insert or update or delete on public.taxonomic_classifications
  for each row execute function public.trg_child_search();
drop trigger if exists trg_eco_search on public.ecological_data;
create trigger trg_eco_search after insert or update or delete on public.ecological_data
  for each row execute function public.trg_child_search();

-- Nemzetség módosításakor a fajnevek és keresőszövegek frissítése
create or replace function public.trg_genus_changed()
returns trigger language plpgsql
set search_path = public, extensions
as $$
declare r record;
begin
  if new.name is distinct from old.name then
    update public.species set scientific_name = new.name || ' ' || epithet where genus_id = new.id;
  end if;
  for r in select id from public.species where genus_id = new.id loop
    perform public.refresh_species_search(r.id);
  end loop;
  return null;
end $$;

drop trigger if exists trg_genus_changed on public.genera;
create trigger trg_genus_changed
  after update of name, family, order_name, class_name, synonyms on public.genera
  for each row execute function public.trg_genus_changed();

-- ---------------------------------------------------------------------
-- 3. Nézetek és RPC függvények
-- ---------------------------------------------------------------------

-- 3.1 Fajkatalógus (kereséshez, szűréshez, kártyákhoz)
create or replace view public.species_catalog
with (security_invoker = true) as
select
  s.id, s.scientific_name, s.epithet, s.author, s.data_status, s.created_at, s.updated_at,
  s.search_text,
  g.id   as genus_id,
  g.name as genus_name,
  g.family, g.order_name, g.class_name,
  coalesce(tc.morph_group, 'unknown') as morph_group,
  tc.raphe_type, tc.symmetry, tc.valve_shape, tc.raphe_present,
  tc.length_min, tc.length_max, tc.width_min, tc.width_max,
  coalesce(e.habitat_types, '{}'::text[]) as habitat_types,
  coalesce(e.environments,  '{}'::text[]) as environments,
  coalesce(e.trophic, 'unknown')          as trophic,
  coalesce(e.rarity,  'unknown')          as rarity,
  e.pollution_tolerance,
  img.thumb_path, img.storage_path as image_path,
  coalesce(ic.n, 0)::int as image_count,
  coalesce(mc.n, 0)::int as model_count,
  (coalesce(mc.n, 0) > 0) as has_model,
  ep.ph_opt, ep.ph_tmin, ep.ph_tmax, ep.ph_width,
  ep.cond_opt, ep.cond_tmin, ep.cond_tmax, ep.cond_width,
  ep.temp_opt, ep.temp_tmin, ep.temp_tmax, ep.temp_width,
  ep.sal_opt, ep.sal_tmin, ep.sal_tmax, ep.sal_width
from public.species s
join public.genera g on g.id = s.genus_id
left join public.taxonomic_classifications tc on tc.species_id = s.id
left join public.ecological_data e on e.species_id = s.id
left join lateral (
  select i.thumb_path, i.storage_path
  from public.species_images i
  where i.species_id = s.id
  order by i.is_primary desc, i.sort_order, i.created_at
  limit 1
) img on true
left join lateral (select count(*) as n from public.species_images  where species_id = s.id) ic on true
left join lateral (select count(*) as n from public.species_3d_models where species_id = s.id) mc on true
left join lateral (
  select
    max(optimum)   filter (where parameter = 'ph')           as ph_opt,
    max(tol_min)   filter (where parameter = 'ph')           as ph_tmin,
    max(tol_max)   filter (where parameter = 'ph')           as ph_tmax,
    max(tol_width) filter (where parameter = 'ph')           as ph_width,
    max(optimum)   filter (where parameter = 'conductivity') as cond_opt,
    max(tol_min)   filter (where parameter = 'conductivity') as cond_tmin,
    max(tol_max)   filter (where parameter = 'conductivity') as cond_tmax,
    max(tol_width) filter (where parameter = 'conductivity') as cond_width,
    max(optimum)   filter (where parameter = 'temperature')  as temp_opt,
    max(tol_min)   filter (where parameter = 'temperature')  as temp_tmin,
    max(tol_max)   filter (where parameter = 'temperature')  as temp_tmax,
    max(tol_width) filter (where parameter = 'temperature')  as temp_width,
    max(optimum)   filter (where parameter = 'salinity')     as sal_opt,
    max(tol_min)   filter (where parameter = 'salinity')     as sal_tmin,
    max(tol_max)   filter (where parameter = 'salinity')     as sal_tmax,
    max(tol_width) filter (where parameter = 'salinity')     as sal_width
  from public.ecological_parameters where species_id = s.id
) ep on true;

-- 3.2 Nemzetségek számlálóval
create or replace view public.genera_overview
with (security_invoker = true) as
select
  g.id, g.name, g.kingdom, g.phylum, g.class_name, g.order_name, g.family, g.author,
  g.description, g.representative_image_path, g.data_status, g.created_at,
  (select count(*) from public.species s where s.genus_id = g.id)::int as species_count
from public.genera g;

-- 3.3 3D modell katalógus
create or replace view public.model_catalog
with (security_invoker = true) as
select
  m.id, m.species_id, m.title, m.description, m.attribution, m.format, m.storage_path,
  m.file_size_bytes, m.data_status, m.created_at,
  s.scientific_name, s.genus_id, g.name as genus_name
from public.species_3d_models m
join public.species s on s.id = m.species_id
join public.genera  g on g.id = s.genus_id;

-- 3.4 Nyitóoldali statisztikák
create or replace function public.atlas_stats()
returns jsonb
language sql stable
set search_path = public
as $$
  select jsonb_build_object(
    'genera',   (select count(*) from public.genera),
    'species',  (select count(*) from public.species),
    'images',   (select count(*) from public.species_images),
    'models',   (select count(*) from public.species_3d_models),
    'centric',  (select count(*) from public.taxonomic_classifications where morph_group = 'centric'),
    'pennate',  (select count(*) from public.taxonomic_classifications where morph_group = 'pennate'),
    'araphid',  (select count(*) from public.taxonomic_classifications where raphe_type = 'araphid'),
    'raphid',   (select count(*) from public.taxonomic_classifications where raphe_type in ('raphid','biraphid','monoraphid')),
    'freshwater', (select count(*) from public.ecological_data where 'freshwater' = any(habitat_types)),
    'marine',     (select count(*) from public.ecological_data where 'marine' = any(habitat_types)),
    'brackish',   (select count(*) from public.ecological_data where 'brackish' = any(habitat_types)),
    'terrestrial',(select count(*) from public.ecological_data where 'terrestrial' = any(habitat_types))
  );
$$;

-- 3.5 Teljes fajprofil egyetlen lekérdezéssel
create or replace function public.get_species_profile(p_id uuid)
returns jsonb
language sql stable
set search_path = public
as $$
  select jsonb_build_object(
    'species',        to_jsonb(s) - 'search_text',
    'genus',          to_jsonb(g),
    'classification', to_jsonb(tc),
    'ecology',        to_jsonb(e),
    'parameters',     coalesce((select jsonb_agg(to_jsonb(q) order by q.parameter) from public.ecological_parameters q where q.species_id = s.id), '[]'::jsonb),
    'distribution',   coalesce((select jsonb_agg(to_jsonb(d) order by d.scope, d.created_at)
                                from public.distribution_records d where d.species_id = s.id), '[]'::jsonb),
    'references',     coalesce((select jsonb_agg(to_jsonb(r) order by r.sort_order, r.ref_year desc nulls last)
                                from public.species_references r where r.species_id = s.id), '[]'::jsonb),
    'images',         coalesce((select jsonb_agg(to_jsonb(i) order by i.is_primary desc, i.sort_order, i.created_at)
                                from public.species_images i where i.species_id = s.id), '[]'::jsonb),
    'models',         coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at)
                                from public.species_3d_models m where m.species_id = s.id), '[]'::jsonb)
  )
  from public.species s
  join public.genera g on g.id = s.genus_id
  left join public.taxonomic_classifications tc on tc.species_id = s.id
  left join public.ecological_data e on e.species_id = s.id
  where s.id = p_id;
$$;

-- 3.6 Elsődleges (reprezentatív) kép beállítása atomikusan (RLS: csak admin)
create or replace function public.set_primary_image(p_image_id uuid)
returns void
language sql
set search_path = public
as $$
  update public.species_images
     set is_primary = (id = p_image_id)
   where species_id = (select species_id from public.species_images where id = p_image_id);
$$;

-- 3.7 Tárhelyhasználat (csak adminisztrátoroknak) – a Free csomag korlátainak figyeléséhez
create or replace function public.storage_usage()
returns jsonb
language plpgsql stable security definer
set search_path = public, storage
as $$
declare r jsonb;
begin
  if not public.is_admin() then
    raise exception 'Csak adminisztrátoroknak elérhető' using errcode = '42501';
  end if;
  select jsonb_build_object(
    'images_bytes', coalesce(sum((metadata->>'size')::bigint) filter (where bucket_id = 'diatom-images'), 0),
    'models_bytes', coalesce(sum((metadata->>'size')::bigint) filter (where bucket_id = 'diatom-3d-models'), 0),
    'object_count', count(*),
    'db_bytes',     pg_database_size(current_database())
  ) into r
  from storage.objects
  where bucket_id in ('diatom-images', 'diatom-3d-models');
  return r;
end $$;
revoke all on function public.storage_usage() from public, anon;
grant execute on function public.storage_usage() to authenticated;

-- ---------------------------------------------------------------------
-- 4. Row Level Security
--    Olvasás: bárki (anon). Írás/módosítás/törlés: csak is_admin().
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array[
    'genera','species','taxonomic_classifications','ecological_data',
    'distribution_records','species_images','species_3d_models','species_references','ecological_parameters'
  ] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "public read" on public.%I', t);
    execute format('drop policy if exists "admin insert" on public.%I', t);
    execute format('drop policy if exists "admin update" on public.%I', t);
    execute format('drop policy if exists "admin delete" on public.%I', t);
    execute format('create policy "public read" on public.%I for select to anon, authenticated using (true)', t);
    execute format('create policy "admin insert" on public.%I for insert to authenticated with check (public.is_admin())', t);
    execute format('create policy "admin update" on public.%I for update to authenticated using (public.is_admin()) with check (public.is_admin())', t);
    execute format('create policy "admin delete" on public.%I for delete to authenticated using (public.is_admin())', t);
  end loop;
end $$;

-- contributors: mindenki csak a saját sorát látja, az admin mindent
alter table public.contributors enable row level security;
drop policy if exists "own or admin read" on public.contributors;
drop policy if exists "admin insert" on public.contributors;
drop policy if exists "admin update" on public.contributors;
drop policy if exists "admin delete" on public.contributors;
create policy "own or admin read" on public.contributors for select to authenticated
  using (user_id = auth.uid() or public.is_admin());
create policy "admin insert" on public.contributors for insert to authenticated with check (public.is_admin());
create policy "admin update" on public.contributors for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "admin delete" on public.contributors for delete to authenticated using (public.is_admin());

-- Jogosultságok (az RLS szűri a tényleges hozzáférést)
grant usage on schema public to anon, authenticated;
grant select on all tables in schema public to anon, authenticated;
grant insert, update, delete on all tables in schema public to authenticated;
revoke all on public.contributors from anon;
grant execute on function public.atlas_stats()                to anon, authenticated;
grant execute on function public.get_species_profile(uuid)    to anon, authenticated;
grant execute on function public.set_primary_image(uuid)      to authenticated;

-- ---------------------------------------------------------------------
-- 5. Storage bucketek és szabályok
--    Útvonalak: diatom-images/{species_id}/{fájl}, diatom-images/{species_id}/thumbs/{fájl},
--               diatom-images/genera/{genus_id}/{fájl}, diatom-3d-models/{species_id}/{fájl}
--    Free csomag: fájlonként max. 50 MB, összesen 1 GB tárhely.
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('diatom-images', 'diatom-images', true, 10485760,
     array['image/jpeg','image/png','image/webp']),
  ('diatom-3d-models', 'diatom-3d-models', true, 52428800,
     array['application/octet-stream','model/stl','model/obj','application/sla',
           'application/vnd.ms-pki.stl','model/x.stl-binary','model/x.stl-ascii','text/plain'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "diatomatlas public read"   on storage.objects;
drop policy if exists "diatomatlas admin insert"  on storage.objects;
drop policy if exists "diatomatlas admin update"  on storage.objects;
drop policy if exists "diatomatlas admin delete"  on storage.objects;

create policy "diatomatlas public read" on storage.objects for select to anon, authenticated
  using (bucket_id in ('diatom-images','diatom-3d-models'));
create policy "diatomatlas admin insert" on storage.objects for insert to authenticated
  with check (bucket_id in ('diatom-images','diatom-3d-models') and public.is_admin());
create policy "diatomatlas admin update" on storage.objects for update to authenticated
  using (bucket_id in ('diatom-images','diatom-3d-models') and public.is_admin())
  with check (bucket_id in ('diatom-images','diatom-3d-models') and public.is_admin());
create policy "diatomatlas admin delete" on storage.objects for delete to authenticated
  using (bucket_id in ('diatom-images','diatom-3d-models') and public.is_admin());

-- ---------------------------------------------------------------------
-- 6. Demonstrációs példaadatok
--    FIGYELEM: data_status = 'demo'. Ezek NEM ellenőrzött tudományos adatok,
--    csak a rendszer kipróbálását szolgálják. Ökológiai adat szándékosan
--    nincs kitöltve ("ismeretlen"), fotó sincs – azokat Neked kell feltölteni.
--    A rendszertani besorolás elterjedt rendszereket követ (pl. AlgaeBase),
--    de publikálás előtt ellenőrizendő.
-- ---------------------------------------------------------------------
insert into public.genera (name, class_name, order_name, family, author, description, taxonomic_notes, data_status)
select v.* from (values
  ('Navicula',   'Bacillariophyceae',  'Naviculales',     'Naviculaceae',     'Bory 1822',
     'Demonstrációs rekord. Pennát, biraphid kovamoszat-nemzetség.',
     'Demonstrációs besorolás – ellenőrizendő (pl. AlgaeBase).', 'demo'),
  ('Nitzschia',  'Bacillariophyceae',  'Bacillariales',   'Bacillariaceae',   'Hassall 1845',
     'Demonstrációs rekord. Pennát, biraphid (csatornás raphéjú) nemzetség.',
     'Demonstrációs besorolás – ellenőrizendő (pl. AlgaeBase).', 'demo'),
  ('Gomphonema', 'Bacillariophyceae',  'Cymbellales',     'Gomphonemataceae', 'Ehrenberg 1832',
     'Demonstrációs rekord. Heteropoláris, pennát, biraphid nemzetség.',
     'Demonstrációs besorolás – ellenőrizendő (pl. AlgaeBase).', 'demo'),
  ('Pinnularia', 'Bacillariophyceae',  'Naviculales',     'Pinnulariaceae',   'Ehrenberg 1843',
     'Demonstrációs rekord. Pennát, biraphid kovamoszat-nemzetség.',
     'Demonstrációs besorolás – ellenőrizendő (pl. AlgaeBase).', 'demo'),
  ('Cymbella',   'Bacillariophyceae',  'Cymbellales',     'Cymbellaceae',     'C.Agardh 1830',
     'Demonstrációs rekord. Aszimmetrikus (dorziventrális), pennát, biraphid nemzetség.',
     'Demonstrációs besorolás – ellenőrizendő (pl. AlgaeBase).', 'demo'),
  ('Ulnaria',    'Fragilariophyceae',  'Fragilariales',   'Fragilariaceae',   '(Kützing) Compère 2001',
     'Demonstrációs rekord. Pennát, araphid (raphé nélküli) nemzetség.',
     'Demonstrációs besorolás – ellenőrizendő; a család besorolása szerzőnként eltérhet.', 'demo'),
  ('Cyclotella', 'Mediophyceae',       'Stephanodiscales','Stephanodiscaceae','(Kützing) Brébisson 1838',
     'Demonstrációs rekord. Centrikus kovamoszat-nemzetség.',
     'Demonstrációs besorolás – ellenőrizendő; az osztály/rend besorolása szerzőnként eltérhet.', 'demo'),
  ('Melosira',   'Coscinodiscophyceae','Melosirales',     'Melosiraceae',     'C.Agardh 1824',
     'Demonstrációs rekord. Centrikus, hengeres sejtekből álló fonalas telepeket képező nemzetség.',
     'Demonstrációs besorolás – ellenőrizendő (pl. AlgaeBase).', 'demo')
) as v(name, class_name, order_name, family, author, description, taxonomic_notes, data_status)
where not exists (select 1 from public.genera g where lower(g.name) = lower(v.name));

insert into public.species (genus_id, epithet, author, taxonomic_notes, data_status)
select g.id, v.epithet, v.author, 'Demonstrációs rekord – nem ellenőrzött adat.', 'demo'
from (values
  ('Navicula',   'lanceolata', '(C.Agardh) Ehrenberg 1838'),
  ('Nitzschia',  'palea',      '(Kützing) W.Smith 1856'),
  ('Gomphonema', 'parvulum',   '(Kützing) Kützing 1849'),
  ('Pinnularia', 'major',      '(Kützing) Rabenhorst 1853'),
  ('Cymbella',   'cymbiformis','C.Agardh 1830'),
  ('Ulnaria',    'ulna',       '(Nitzsch) Compère 2001'),
  ('Cyclotella', 'meneghiniana','Kützing 1844'),
  ('Melosira',   'varians',    'C.Agardh 1827')
) as v(genus, epithet, author)
join public.genera g on lower(g.name) = lower(v.genus)
where not exists (select 1 from public.species s where s.genus_id = g.id and lower(s.epithet) = lower(v.epithet));

-- Morfológiai főcsoport (a nemzetség ismert szerkezete alapján); egyéb mező üres = ismeretlen
insert into public.taxonomic_classifications (species_id, morph_group, raphe_type, raphe_present)
select s.id,
       case when s.scientific_name like 'Cyclotella %' or s.scientific_name like 'Melosira %'
            then 'centric' else 'pennate' end,
       case when s.scientific_name like 'Ulnaria %' then 'araphid'
            when s.scientific_name like 'Cyclotella %' or s.scientific_name like 'Melosira %' then null
            else 'biraphid' end,
       case when s.scientific_name like 'Ulnaria %' then false
            when s.scientific_name like 'Cyclotella %' or s.scientific_name like 'Melosira %' then false
            else true end
from public.species s
where s.data_status = 'demo'
on conflict (species_id) do nothing;

-- Ökológiai sor: minden érték "ismeretlen" (nem találunk ki adatot)
insert into public.ecological_data (species_id)
select s.id from public.species s where s.data_status = 'demo'
on conflict (species_id) do nothing;

-- ---------------------------------------------------------------------
-- 7. Az első adminisztrátor kijelölése
--    1) Supabase → Authentication → Users → "Add user" (e-mail + jelszó,
--       pipáld be az "Auto Confirm User" opciót).
--    2) Írd át lent az e-mail címet a sajátodra, és futtasd ezt a blokkot
--       (külön is futtatható).
-- ---------------------------------------------------------------------
do $$
declare
  v_email text := 'horvath.bendeguz2013@gmail.com';  
  v_id uuid;
begin
  select id into v_id from auth.users where lower(email) = lower(v_email);
  if v_id is null then
    raise notice 'Nincs ilyen felhasználó (%). Hozd létre az Authentication → Users menüben, majd futtasd újra ezt a blokkot.', v_email;
  else
    insert into public.contributors (user_id, display_name, role)
    values (v_id, 'Adminisztrátor', 'admin')
    on conflict (user_id) do update set role = 'admin';
    raise notice 'Adminisztrátor kijelölve: %', v_email;
  end if;
end $$;
