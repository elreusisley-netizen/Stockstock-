-- =====================================================================
--  MIGRATION 9 — l'administrateur pose un mot de passe depuis l'appli
--
--  À exécuter après la migration 8. Rejouable, additive.
--
--  Pourquoi. Depuis que l'entrée se fait par mot de passe, il y a deux
--  situations où quelqu'un reste dehors : le compte né du lien magique
--  qui n'a jamais eu de mot de passe, et la vendeuse qui a oublié le
--  sien. Il n'y a pas de réinitialisation par email ici — c'est
--  justement ce qui ne marchait pas. Sans cette fonction, le patron
--  doit ouvrir l'éditeur SQL de Supabase à chaque fois : inacceptable
--  pour un outil qu'on vend à des commerçants.
--
--  Ce que la fonction autorise, et surtout ce qu'elle refuse :
--   • seul un administrateur de l'entreprise peut l'appeler ;
--   • uniquement sur un membre actif de SON entreprise ;
--   • jamais sur le propriétaire, sauf le propriétaire lui-même.
--     Sans cette dernière règle, un administrateur pourrait poser un
--     mot de passe sur le compte du patron et prendre sa place. Le
--     cahier des charges dit que la propriété ne se retire pas : elle
--     ne se vole pas non plus.
--
--  Chaque emploi est inscrit au journal : on doit pouvoir dire qui a
--  changé le mot de passe de qui, et quand.
-- =====================================================================

-- ------------------------------------------------- 1. la fonction
create or replace function definir_mot_de_passe(p_profil uuid, p_mdp text)
returns void language plpgsql security definer
set search_path = public, auth, extensions, pg_temp as $$
declare v_org uuid; v_proprio uuid; v_mail text;
begin
  if auth.uid() is null then raise exception 'Connexion requise'; end if;
  if p_mdp is null or length(p_mdp) < 8 then
    raise exception 'Le mot de passe doit faire au moins 8 caractères.';
  end if;

  --  L'entreprise où l'appelant est administrateur ET où la personne
  --  visée est membre. S'il n'y en a aucune, il n'a rien à y faire.
  select m.organisation_id into v_org
    from membres m
   where m.profil_id = p_profil
     and est_admin(m.organisation_id)
   limit 1;

  if v_org is null then
    raise exception 'Cette personne ne fait pas partie d''une entreprise que tu administres.';
  end if;

  select o.proprietaire into v_proprio from organisations o where o.id = v_org;
  if v_proprio = p_profil and p_profil <> auth.uid() then
    raise exception 'Le mot de passe du propriétaire ne peut être changé que par lui-même.';
  end if;

  select u.email into v_mail from auth.users u where u.id = p_profil;
  if v_mail is null then
    raise exception 'Compte introuvable.';
  end if;

  update auth.users
     set encrypted_password = extensions.crypt(p_mdp, extensions.gen_salt('bf')),
         --  Un compte né d'un lien magique peut n'avoir jamais été
         --  confirmé : sans cela la connexion par mot de passe échoue.
         email_confirmed_at = coalesce(email_confirmed_at, now()),
         updated_at = now()
   where id = p_profil;

  --  Trace : qui, pour qui, quand. Jamais le mot de passe lui-même.
  insert into journal (organisation_id, entite, entite_id, action, diff, acteur_id)
  values (v_org, 'acces', p_profil, 'modification',
          jsonb_build_object('mot_de_passe', 'défini par un administrateur',
                             'compte', v_mail),
          auth.uid());
end $$;

revoke all on function definir_mot_de_passe(uuid, text) from public;
grant execute on function definir_mot_de_passe(uuid, text) to authenticated;

-- --------------------------------- 2. qui peut déjà entrer, et qui non
--  L'écran d'équipe doit pouvoir le dire sans lire auth.users, qui
--  reste fermée. Une fonction, pas une vue : on ne rend qu'un booléen
--  par membre de son entreprise, rien d'autre.
create or replace function acces_etablis(p_org uuid)
returns table (profil_id uuid, a_un_mot_de_passe boolean)
language sql security definer
set search_path = public, auth, pg_temp as $$
  select m.profil_id,
         (u.encrypted_password is not null and u.encrypted_password <> '')
    from membres m
    join auth.users u on u.id = m.profil_id
   where m.organisation_id = p_org
     and est_admin(p_org);
$$;

revoke all on function acces_etablis(uuid) from public;
grant execute on function acces_etablis(uuid) to authenticated;

-- ------------------------------------------------------------ 3. contrôle
select 'migration 9 terminée' as resultat,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname in ('definir_mot_de_passe','acces_etablis')) as fonctions_2,
       (select count(*) from pg_proc where pronamespace = 'public'::regnamespace
         and proname = 'definir_mot_de_passe' and prosecdef) as en_definer_1;
