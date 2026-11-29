-- =====================================================================
--  MIGRATION 4 — gestion de l'équipe
--
--  À exécuter après la migration 3. Rejouable, additive, aucune donnée
--  existante n'est modifiée : tous les membres actuels restent actifs.
--
--  Ce que ça apporte :
--   • désactiver un compte sans le supprimer, et le réactiver ;
--   • la date de dernière connexion de chaque collaborateur ;
--   • le rôle vendeur accepté par changer_role ;
--   • les invitations qui portent réellement le rôle choisi.
--
--  Désactiver n'est pas cosmétique : un compte désactivé cesse d'être
--  membre aux yeux de la base, donc toutes les politiques se referment
--  sur lui à la seconde près. Ses données restent intactes.
-- =====================================================================

-- --------------------------------------------------------- 1. colonnes
alter table membres add column if not exists actif boolean not null default true;
alter table membres add column if not exists desactive_le timestamptz;
alter table profils add column if not exists derniere_connexion timestamptz;

-- ------------------------------------- 2. un compte désactivé n'est plus membre
--  C'est la seule modification de comportement de cette migration, et
--  elle ne touche personne : tous les membres existants ont actif = true.
create or replace function est_membre(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid()
                    and m.actif);
$$;

create or replace function est_admin(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid()
                    and m.actif and m.role = 'admin');
$$;

create or replace function est_vendeur(org uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from membres m
                  where m.organisation_id = org and m.profil_id = auth.uid()
                    and m.actif and m.role::text = 'vendeur');
$$;

-- --------------------------------------------- 3. activer et désactiver
create or replace function definir_actif(p_org uuid, p_profil uuid, p_actif boolean)
returns void language plpgsql security definer
set search_path = public, pg_temp as $$
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut gérer les accès.';
  end if;
  if p_profil = auth.uid() then
    raise exception 'Tu ne peux pas désactiver ton propre compte.';
  end if;
  if est_proprietaire(p_org, p_profil) and not p_actif then
    raise exception 'Le propriétaire de l''espace ne peut pas être désactivé.';
  end if;

  update membres
     set actif = p_actif,
         desactive_le = case when p_actif then null else now() end
   where organisation_id = p_org and profil_id = p_profil;
end $$;

-- ----------------------------------------- 4. le rôle vendeur est accepté
create or replace function changer_role(p_org uuid, p_profil uuid, p_role text)
returns void language plpgsql security definer
set search_path = public, pg_temp as $$
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut gérer les accès.';
  end if;
  if p_role not in ('admin', 'membre', 'vendeur') then
    raise exception 'Rôle inconnu.';
  end if;
  if est_proprietaire(p_org, p_profil) and p_role <> 'admin' then
    raise exception 'Le propriétaire reste administrateur.';
  end if;
  if p_profil = auth.uid() and p_role <> 'admin' then
    raise exception 'Tu ne peux pas retirer tes propres droits d''administrateur.';
  end if;

  update membres set role = p_role::role_membre
   where organisation_id = p_org and profil_id = p_profil;
end $$;

-- ------------------------------------- 5. inviter en choisissant le rôle
--  L'insertion directe dans invitations reste possible pour un admin,
--  mais elle ne contrôlait pas le rôle demandé. On passe par une
--  fonction, et on refuse tout rôle inventé.
create or replace function inviter(p_org uuid, p_email text, p_role text default 'membre')
returns uuid language plpgsql security definer
set search_path = public, pg_temp as $$
declare mail text; id_inv uuid;
begin
  if not est_admin(p_org) then
    raise exception 'Seul un administrateur peut inviter.';
  end if;
  if p_role not in ('admin', 'membre', 'vendeur') then
    raise exception 'Rôle inconnu.';
  end if;

  mail := lower(trim(coalesce(p_email, '')));
  if mail = '' or mail not like '%_@_%.__%' then
    raise exception 'Adresse e-mail invalide.';
  end if;

  if exists (select 1 from membres m join profils p on p.id = m.profil_id
              where m.organisation_id = p_org and lower(p.email) = mail) then
    raise exception 'Cette personne fait déjà partie de l''équipe.';
  end if;

  -- une invitation en attente par adresse : la nouvelle remplace l'ancienne
  delete from invitations
   where organisation_id = p_org and lower(email) = mail and accepte_le is null;

  insert into invitations (organisation_id, email, role, cree_par)
  values (p_org, mail, p_role::role_membre, auth.uid())
  returning id into id_inv;

  return id_inv;
end $$;

-- --------------------------------------------- 6. noter la connexion
--  Appelée par l'application à l'ouverture de session.
create or replace function noter_connexion()
returns void language plpgsql security definer
set search_path = public, pg_temp as $$
begin
  if auth.uid() is null then return; end if;
  update profils set derniere_connexion = now() where id = auth.uid();
end $$;

-- ------------------------------------------------------------ 7. contrôle
select 'migration 4 terminée' as resultat,
       (select count(*) from information_schema.columns
         where table_name = 'membres' and column_name in ('actif', 'desactive_le')) as colonnes_membres_2,
       (select count(*) from information_schema.columns
         where table_name = 'profils' and column_name = 'derniere_connexion') as derniere_connexion_1,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('definir_actif', 'inviter', 'noter_connexion')) as fonctions_3,
       (select count(*) from membres where actif) as membres_actifs;
