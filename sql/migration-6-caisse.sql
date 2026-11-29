-- =====================================================================
--  MIGRATION 6 — la caisse
--
--  À exécuter après la migration 5. Rejouable, additive.
--
--  Ce que ça apporte :
--   • une caisse qu'on ouvre le matin avec son fond, et qu'on clôture
--     le soir en comptant ce qu'on a réellement ;
--   • le montant théorique calculé depuis les ventes enregistrées,
--     moyen de paiement par moyen de paiement ;
--   • l'écart entre le compté et le théorique, conservé tel quel.
--
--  Règle absolue, demandée par le cahier des charges : on ne corrige
--  JAMAIS une vente pour faire disparaître un écart. L'écart est un
--  fait, il se constate et se commente, il ne se maquille pas.
--
--  La signature d'enregistrer_vente ne change pas : la fonction va
--  chercher elle-même la caisse ouverte. Changer sa signature a déjà
--  cassé les ventes une fois, en laissant deux versions en concurrence.
-- =====================================================================

-- ---------------------------------------------------------- 1. la table
create table if not exists caisses (
  id              uuid primary key default gen_random_uuid(),
  organisation_id uuid not null references organisations on delete cascade,
  boutique_id     uuid references boutiques on delete set null,

  ouverte_par     uuid references profils,
  ouverte_le      timestamptz not null default now(),
  fond_initial    numeric(12,2) not null default 0,

  cloturee_par    uuid references profils,
  cloturee_le     timestamptz,
  theorique       jsonb,      -- { "Espèces": 200000, "Mobile Money": 150000 }
  compte          jsonb,      -- ce que la personne a réellement trouvé
  ecart           numeric(12,2),
  commentaire     text
);
create index if not exists idx_caisses_ouverte
  on caisses (organisation_id, boutique_id, ouverte_par) where cloturee_le is null;
create index if not exists idx_caisses_org on caisses (organisation_id, ouverte_le desc);

alter table caisses enable row level security;

--  Un vendeur ne voit que ses propres caisses ; les autres voient tout.
drop policy if exists caisses_lecture on caisses;
create policy caisses_lecture on caisses for select
  using (voit_les_couts(organisation_id) or ouverte_par = auth.uid());
--  Aucune écriture directe : seules les fonctions ci-dessous écrivent.

-- --------------------------------------- 2. rattacher les ventes à la caisse
alter table operations add column if not exists caisse_id uuid references caisses on delete set null;
create index if not exists idx_operations_caisse on operations (caisse_id);

create or replace function caisse_ouverte(p_org uuid, p_boutique uuid default null)
returns uuid language sql stable security definer
set search_path = public, pg_temp as $$
  select c.id from caisses c
   where c.organisation_id = p_org
     and c.ouverte_par = auth.uid()
     and c.cloturee_le is null
     and c.boutique_id is not distinct from coalesce(p_boutique, ma_boutique(p_org))
   order by c.ouverte_le desc
   limit 1;
$$;

-- ------------------------------------------------------ 3. ouvrir la caisse
create or replace function ouvrir_caisse(p_op uuid, p_org uuid,
                                         p_fond numeric default 0,
                                         p_boutique uuid default null)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; cible uuid; id_caisse uuid;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  cible := coalesce(ma_boutique(p_org), p_boutique);

  if caisse_ouverte(p_org, cible) is not null then
    raise exception 'Une caisse est déjà ouverte. Clôture-la avant d''en ouvrir une autre.';
  end if;

  insert into caisses (organisation_id, boutique_id, ouverte_par, fond_initial)
  values (p_org, cible, auth.uid(), coalesce(p_fond, 0))
  returning id into id_caisse;

  deja := jsonb_build_object('caisse', id_caisse, 'fond', coalesce(p_fond, 0));
  insert into operations (id, organisation_id, type, charge, resultat, auteur, caisse_id)
  values (p_op, p_org, 'ouverture_caisse',
          jsonb_build_object('fond', p_fond, 'boutique', cible),
          deja, auth.uid(), id_caisse);
  return deja;
end $$;

-- ------------------------- 4. ce que la caisse devrait contenir
--  Calculé depuis les ventes réellement enregistrées, jamais saisi.
create or replace function theorique_caisse(p_caisse uuid)
returns jsonb language sql stable security definer
set search_path = public, pg_temp as $$
  select coalesce(jsonb_object_agg(canal, montant), '{}'::jsonb)
    from (
      select coalesce(nullif(trim(o.charge ->> 'canal'), ''), 'Non précisé') as canal,
             sum((o.resultat ->> 'montant')::numeric) as montant
        from operations o
       where o.caisse_id = p_caisse and o.type = 'vente'
       group by 1
    ) s;
$$;

-- ----------------------------------------------------- 5. clôturer la caisse
create or replace function cloturer_caisse(p_op uuid, p_caisse uuid,
                                           p_compte jsonb,
                                           p_commentaire text default null)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; c caisses; th jsonb; tot_th numeric; tot_cp numeric; e numeric;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  select * into c from caisses where id = p_caisse;
  if c is null then raise exception 'Caisse introuvable'; end if;
  if not est_membre(c.organisation_id) then raise exception 'Accès refusé'; end if;
  if c.ouverte_par <> auth.uid() and not est_admin(c.organisation_id) then
    raise exception 'Seule la personne qui a ouvert cette caisse, ou un administrateur, peut la clôturer.';
  end if;
  if c.cloturee_le is not null then
    raise exception 'Cette caisse est déjà clôturée.';
  end if;

  th := theorique_caisse(p_caisse);

  select coalesce(sum(value::numeric), 0) into tot_th from jsonb_each_text(th);
  select coalesce(sum(value::numeric), 0) into tot_cp
    from jsonb_each_text(coalesce(p_compte, '{}'::jsonb));

  -- Le fond initial fait partie de ce qu'on doit retrouver en espèces.
  tot_th := tot_th + coalesce(c.fond_initial, 0);
  e := tot_cp - tot_th;

  update caisses
     set cloturee_par = auth.uid(), cloturee_le = now(),
         theorique = th, compte = coalesce(p_compte, '{}'::jsonb),
         ecart = e, commentaire = nullif(trim(coalesce(p_commentaire, '')), '')
   where id = p_caisse;

  deja := jsonb_build_object('caisse', p_caisse, 'theorique', tot_th,
                             'compte', tot_cp, 'ecart', e, 'detail', th);

  insert into operations (id, organisation_id, type, charge, resultat, auteur, caisse_id)
  values (p_op, c.organisation_id, 'cloture_caisse',
          jsonb_build_object('compte', p_compte, 'commentaire', p_commentaire),
          deja, auth.uid(), p_caisse);

  return deja;
end $$;

-- ------------------ 6. la vente rejoint d'elle-même la caisse ouverte
--  Même signature qu'avant : on ne rejoue pas l'erreur de la migration 5.
create or replace function enregistrer_vente(
    p_op        uuid,
    p_org       uuid,
    p_produit   uuid,
    p_couleur   text,
    p_taille    text,
    p_quantite  integer,
    p_prix      numeric,
    p_canal     text,
    p_acheteur  text,
    p_boutique  uuid default null)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare deja jsonb; ids uuid[]; n integer; cible uuid; caisse uuid;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;
  if p_op is null then raise exception 'Identifiant d''opération manquant'; end if;
  if p_quantite is null or p_quantite < 1 then raise exception 'Quantité invalide'; end if;
  if p_prix is null or p_prix < 0 then raise exception 'Prix invalide'; end if;

  select o.resultat into deja from operations o where o.id = p_op;
  if found then return deja; end if;

  cible := coalesce(ma_boutique(p_org), p_boutique);
  -- Pas de caisse ouverte : la vente passe quand même. Refuser ici
  -- bloquerait une vendeuse qui a oublié d'ouvrir, au pire moment.
  caisse := caisse_ouverte(p_org, cible);

  select array_agg(x.id) into ids from (
    select a.id from articles a
     where a.organisation_id = p_org
       and a.produit_id = p_produit
       and a.statut = 'stock'
       and a.supprime_le is null
       and coalesce(a.couleur, '') = coalesce(p_couleur, '')
       and coalesce(a.taille, '')  = coalesce(p_taille, '')
       and (cible is null or a.boutique_id is not distinct from cible)
     order by a.date_achat nulls last, a.cree_le
     limit p_quantite
     for update skip locked
  ) x;

  n := coalesce(array_length(ids, 1), 0);
  if n < p_quantite then
    raise exception 'Stock insuffisant : % disponible(s) pour % demandé(s)', n, p_quantite;
  end if;

  update articles
     set statut = 'vendu', prix = p_prix, canal = p_canal,
         acheteur = nullif(trim(coalesce(p_acheteur, '')), ''),
         date_vente = current_date, date_remise = current_date
   where id = any(ids);

  deja := jsonb_build_object('articles', to_jsonb(ids), 'quantite', n,
                             'montant', p_prix * n, 'boutique', cible,
                             'caisse', caisse);

  insert into operations (id, organisation_id, type, charge, resultat, auteur, caisse_id)
  values (p_op, p_org, 'vente',
          jsonb_build_object('produit', p_produit, 'couleur', p_couleur,
                             'taille', p_taille, 'quantite', p_quantite,
                             'prix', p_prix, 'canal', p_canal,
                             'acheteur', p_acheteur, 'boutique', cible),
          deja, auth.uid(), caisse);

  return deja;
end $$;

-- ------------------------------------------------------------ 7. contrôle
select 'migration 6 terminée' as resultat,
       (select count(*) from information_schema.tables where table_name = 'caisses') as table_1,
       (select count(*) from information_schema.columns
         where table_name = 'operations' and column_name = 'caisse_id') as rattachement_1,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('ouvrir_caisse','cloturer_caisse','caisse_ouverte','theorique_caisse')) as fonctions_4,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname = 'enregistrer_vente') as une_seule_vente_1;
