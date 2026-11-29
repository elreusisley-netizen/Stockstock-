-- =====================================================================
--  MIGRATION 7 — notifications et rapport quotidien
--
--  À exécuter après la migration 6. Rejouable, additive.
--
--  Ce que ça apporte :
--   • une table de notifications que l'application lit, alimentée par
--     des faits réels et non par un bouton d'interface ;
--   • trois faits qui en produisent une, tout de suite : un écart de
--     caisse à la clôture, un stock qui tombe au seuil, une vente
--     annulée par quelqu'un d'autre ;
--   • un rapport quotidien calculé en base, posé le soir comme une
--     notification, et consultable à la demande.
--
--  Une notification est adressée : soit à une personne, soit à ceux qui
--  voient les coûts (le patron et ses administrateurs). Une vendeuse ne
--  doit pas recevoir l'écart de caisse d'une collègue.
--
--  Rien n'est inventé : si la journée n'a produit aucune vente, le
--  rapport n'est pas posé. Une base de production ne doit pas se
--  remplir de lignes vides.
-- =====================================================================

-- ---------------------------------------------------------- 1. la table
create table if not exists notifications (
  id              uuid primary key default gen_random_uuid(),
  organisation_id uuid not null references organisations on delete cascade,

  --  null = pour tous ceux qui voient les coûts (patron, administrateurs)
  destinataire    uuid references profils on delete cascade,

  type            text not null,     -- ecart_caisse | stock_faible | annulation | rapport
  titre           text not null,
  corps           text,
  donnees         jsonb not null default '{}'::jsonb,

  lu_le           timestamptz,
  cree_le         timestamptz not null default now()
);
create index if not exists idx_notifications_org
  on notifications (organisation_id, cree_le desc);
create index if not exists idx_notifications_non_lues
  on notifications (organisation_id, destinataire) where lu_le is null;

alter table notifications enable row level security;

drop policy if exists notifications_lecture on notifications;
create policy notifications_lecture on notifications for select
  using (est_membre(organisation_id)
         and (destinataire = auth.uid()
              or (destinataire is null and voit_les_couts(organisation_id))));

--  Marquer comme lu est la seule écriture permise, et seulement sur ce
--  qu'on a le droit de lire. Le reste passe par les fonctions.
drop policy if exists notifications_marquage on notifications;
create policy notifications_marquage on notifications for update
  using (est_membre(organisation_id)
         and (destinataire = auth.uid()
              or (destinataire is null and voit_les_couts(organisation_id))))
  with check (est_membre(organisation_id)
         and (destinataire = auth.uid()
              or (destinataire is null and voit_les_couts(organisation_id))));

-- ------------------------------------------------- 2. poser une notification
--  Dédoublonnée : la même chose, le même jour, pour le même destinataire,
--  n'est posée qu'une fois. Sans cela, dix ventes d'affilée sur un
--  produit en fin de stock produiraient dix alertes identiques.
create or replace function notifier(
    p_org         uuid,
    p_destinataire uuid,
    p_type        text,
    p_titre       text,
    p_corps       text default null,
    p_donnees     jsonb default '{}'::jsonb,
    p_cle         text default null)
returns uuid language plpgsql security definer
set search_path = public, pg_temp as $$
declare existante uuid; cle text;
begin
  cle := coalesce(p_cle, p_type || '|' || p_titre);

  select n.id into existante from notifications n
   where n.organisation_id = p_org
     and n.destinataire is not distinct from p_destinataire
     and n.type = p_type
     and coalesce(n.donnees ->> 'cle', n.type || '|' || n.titre) = cle
     and n.cree_le >= date_trunc('day', now())
   limit 1;
  if existante is not null then
    return existante;
  end if;

  insert into notifications (organisation_id, destinataire, type, titre, corps, donnees)
  values (p_org, p_destinataire, p_type, p_titre, p_corps,
          coalesce(p_donnees, '{}'::jsonb) || jsonb_build_object('cle', cle))
  returning id into existante;
  return existante;
end $$;

-- ------------------------------------------------------ 3. marquer comme lu
create or replace function marquer_lu(p_org uuid, p_notification uuid default null)
returns integer language plpgsql security definer
set search_path = public, pg_temp as $$
declare n integer;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if not est_membre(p_org) then raise exception 'Accès refusé'; end if;

  update notifications
     set lu_le = now()
   where organisation_id = p_org
     and lu_le is null
     and (p_notification is null or id = p_notification)
     and (destinataire = auth.uid()
          or (destinataire is null and voit_les_couts(p_org)));
  get diagnostics n = row_count;
  return n;
end $$;

-- ------------------------------------------- 3 bis. écrire un montant
--  to_char dépend de la locale du serveur : sur une base en « C » il
--  rend « -5,000. », avec un séparateur anglais et un point qui traîne.
--  On écrit donc les montants nous-mêmes, en séparant les milliers par
--  une espace, sans décimales quand il n'y en a pas.
--
--  La devise n'est pas ajoutée ici : elle appartient aux réglages, et
--  l'application la connaît. Le montant brut reste dans « donnees »
--  pour qu'elle puisse réécrire la ligne à sa façon.
create or replace function montant_texte(m numeric)
returns text language sql immutable as $$
  select case when m is null then ''
              when m < 0 then '-' else '' end ||
         replace(
           regexp_replace(
             case when m = trunc(m) then trunc(abs(m))::text
                  else trim(to_char(abs(m), 'FM9999999990.00')) end,
             '(\d)(?=(\d{3})+(\D|$))', '\1 ', 'g'),
           '.', ',');   -- virgule décimale, comme dans l'interface
$$;

-- --------------------------------------- 4. un écart de caisse se signale
--  Déclenché par la clôture elle-même, pas par l'interface : une caisse
--  clôturée depuis n'importe où produit l'alerte.
create or replace function signaler_ecart()
returns trigger language plpgsql security definer
set search_path = public, pg_temp as $$
declare nom text;
begin
  if new.cloturee_le is null or coalesce(new.ecart, 0) = 0 then
    return new;
  end if;
  if old.cloturee_le is not null then
    return new;   -- déjà clôturée, rien de neuf
  end if;

  select p.email into nom from profils p where p.id = new.ouverte_par;

  perform notifier(
    new.organisation_id, null, 'ecart_caisse',
    case when new.ecart < 0 then 'Manque en caisse' else 'Excédent en caisse' end,
    coalesce(split_part(nom, '@', 1), 'Une caisse') || ' a clôturé avec un écart de '
      || montant_texte(new.ecart) || '.'
      || coalesce(' « ' || new.commentaire || ' »', ''),
    jsonb_build_object('caisse', new.id, 'ecart', new.ecart,
                       'par', new.ouverte_par),
    'ecart|' || new.id::text);
  return new;
end $$;

drop trigger if exists trg_caisse_ecart on caisses;
create trigger trg_caisse_ecart after update on caisses
  for each row execute function signaler_ecart();

-- ------------------------------------- 5. un stock qui tombe au seuil
--  Le seuil vit dans les réglages de l'entreprise ; à défaut, 2.
create or replace function seuil_stock_faible(p_org uuid)
returns integer language sql stable
set search_path = public, pg_temp as $$
  select coalesce((select (valeurs ->> 'seuilStockFaible')::integer
                     from reglages where organisation_id = p_org), 2);
$$;

create or replace function signaler_stock_faible()
returns trigger language plpgsql security definer
set search_path = public, pg_temp as $$
declare reste integer; seuil integer; nom text;
begin
  --  Seule une sortie de stock peut faire tomber sous le seuil.
  if new.statut = 'stock' or old.statut <> 'stock' then
    return new;
  end if;

  seuil := seuil_stock_faible(new.organisation_id);

  select count(*) into reste from articles a
   where a.organisation_id = new.organisation_id
     and a.produit_id = new.produit_id
     and a.statut = 'stock'
     and a.supprime_le is null;

  if reste > seuil then
    return new;
  end if;

  select p.nom into nom from produits p where p.id = new.produit_id;

  perform notifier(
    new.organisation_id, null, 'stock_faible',
    coalesce(nom, 'Un produit') || ' : ' || reste || ' en stock',
    case when reste = 0 then 'Il n''en reste plus un seul.'
         else 'Le seuil d''alerte est à ' || seuil || '.' end,
    jsonb_build_object('produit', new.produit_id, 'reste', reste),
    'stock|' || new.produit_id::text || '|' || reste::text);
  return new;
end $$;

drop trigger if exists trg_stock_faible on articles;
create trigger trg_stock_faible after update of statut on articles
  for each row execute function signaler_stock_faible();

-- --------------------------- 6. une vente annulée par quelqu'un d'autre
--  La vendeuse doit l'apprendre : son chiffre du jour vient de changer.
create or replace function signaler_annulation()
returns trigger language plpgsql security definer
set search_path = public, pg_temp as $$
declare auteur_vente uuid; montant numeric;
begin
  if new.type <> 'annulation' then
    return new;
  end if;

  select o.auteur, (o.resultat ->> 'montant')::numeric
    into auteur_vente, montant
    from operations o
   where o.id = (new.charge ->> 'vente')::uuid;

  if auteur_vente is null or auteur_vente = new.auteur then
    return new;   -- elle l'a annulée elle-même
  end if;

  perform notifier(
    new.organisation_id, auteur_vente, 'annulation',
    'Une de tes ventes a été annulée',
    case when montant is null then null
         else 'Vente de ' || montant_texte(montant) || ' annulée.' end,
    jsonb_build_object('vente', new.charge ->> 'vente'),
    'annul|' || (new.charge ->> 'vente'));
  return new;
end $$;

drop trigger if exists trg_annulation on operations;
create trigger trg_annulation after insert on operations
  for each row execute function signaler_annulation();

-- ------------------------------------------------- 7. le rapport du jour
--  Calculé en base, à partir des ventes réellement enregistrées. Sert à
--  l'écran de pilotage comme au rapport du soir, pour que les deux ne
--  puissent pas donner deux chiffres différents.
create or replace function rapport_jour(p_org uuid, p_jour date default current_date)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp as $$
declare r jsonb;
begin
  if auth.uid() is not null and not est_membre(p_org) then
    raise exception 'Accès refusé';
  end if;

  select jsonb_build_object(
    'jour', p_jour,
    'ventes', coalesce(v.n, 0),
    'montant', coalesce(v.montant, 0),
    'par_canal', coalesce(c.detail, '{}'::jsonb),
    'caisses', coalesce(k.n, 0),
    'ecart', coalesce(k.ecart, 0),
    'stock_faible', coalesce(s.n, 0))
  into r
  from (select count(*) n, coalesce(sum(a.prix), 0) montant
          from articles a
         where a.organisation_id = p_org and a.statut = 'vendu'
           and a.supprime_le is null and a.date_vente = p_jour) v
  left join (select jsonb_object_agg(canal, montant) detail
               from (select coalesce(a.canal, 'Non précisé') canal,
                            coalesce(sum(a.prix), 0) montant
                       from articles a
                      where a.organisation_id = p_org and a.statut = 'vendu'
                        and a.supprime_le is null and a.date_vente = p_jour
                      group by 1) x) c on true
  left join (select count(*) n, coalesce(sum(ca.ecart), 0) ecart
               from caisses ca
              where ca.organisation_id = p_org
                and ca.cloturee_le::date = p_jour) k on true
  left join (select count(*) n from (
               select a.produit_id
                 from articles a
                where a.organisation_id = p_org and a.statut = 'stock'
                  and a.supprime_le is null
                group by a.produit_id
               having count(*) <= seuil_stock_faible(p_org)) y) s on true;

  return r;
end $$;

-- ------------------------------------------- 8. poser le rapport du soir
--  Appelée sans utilisateur connecté par la planification : elle ne
--  vérifie donc pas est_membre, mais n'écrit qu'une notification
--  adressée à ceux qui voient les coûts.
--
--  Une journée sans vente ni clôture ne produit rien.
create or replace function poser_rapports(p_jour date default current_date)
returns integer language plpgsql security definer
set search_path = public, pg_temp as $$
declare o record; r jsonb; n integer := 0;
begin
  for o in select id from organisations loop
    r := rapport_jour(o.id, p_jour);
    continue when (r ->> 'ventes')::integer = 0 and (r ->> 'caisses')::integer = 0;

    perform notifier(
      o.id, null, 'rapport',
      'Rapport du ' || to_char(p_jour, 'DD/MM'),
      (r ->> 'ventes') || ' vente(s) pour ' ||
        montant_texte((r ->> 'montant')::numeric) ||
        case when (r ->> 'caisses')::integer > 0
             then ' · écart de caisse ' || montant_texte((r ->> 'ecart')::numeric)
             else '' end ||
        case when (r ->> 'stock_faible')::integer > 0
             then ' · ' || (r ->> 'stock_faible') || ' produit(s) en stock faible'
             else '' end,
      r, 'rapport|' || p_jour::text);
    n := n + 1;
  end loop;
  return n;
end $$;

-- --------------------------------- 9. la planification du soir (si possible)
--  Comme pour la sauvegarde hebdomadaire : si pg_cron n'est pas
--  disponible, l'installation reste valide et le rapport se demande à la
--  main depuis l'application.
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule('rapport-quotidien')
    where exists (select 1 from cron.job where jobname = 'rapport-quotidien');
  perform cron.schedule('rapport-quotidien', '0 21 * * *',
                        $job$select poser_rapports()$job$);
exception when others then
  raise notice 'pg_cron indisponible : rapport quotidien non planifié (%).', sqlerrm;
end $$;

-- ------------------------------------------------------------ 10. contrôle
select 'migration 7 terminée' as resultat,
       (select count(*) from information_schema.tables
         where table_name = 'notifications') as table_1,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('notifier','marquer_lu','rapport_jour','poser_rapports',
                         'seuil_stock_faible','montant_texte')) as fonctions_6,
       (select count(*) from pg_trigger
         where tgname in ('trg_caisse_ecart','trg_stock_faible','trg_annulation')) as declencheurs_3,
       (select count(*) from pg_policies
         where schemaname = 'public' and tablename = 'notifications') as politiques_2;
