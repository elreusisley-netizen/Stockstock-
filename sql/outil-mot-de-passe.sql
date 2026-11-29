-- =====================================================================
--  Poser un mot de passe sur un ou plusieurs comptes existants
--
--  À exécuter dans l'éditeur SQL de Supabase, par le propriétaire du
--  projet. Ce n'est pas une migration : rien n'est ajouté au schéma.
--
--  Quand s'en servir. Les comptes nés du lien magique n'ont jamais eu
--  de mot de passe : « Créer mon accès » répond alors « Cette adresse a
--  déjà un accès », et « Se connecter » refuse faute de mot de passe.
--  Ce script débloque ces comptes-là.
--
--  Pour quelqu'un qui n'a jamais ouvert l'application, rien à faire
--  ici : il crée son accès lui-même depuis l'écran de connexion.
--
--  Chacun pourra ensuite changer son mot de passe depuis l'application,
--  dans Réglages → Mon compte.
-- =====================================================================

do $$
declare
  --  Une ligne par personne : (adresse, mot de passe).
  --  Ajoute, retire, modifie à volonté.
  v_comptes text[][] := array[
    ['vanessabasosila@gmail.com', 'A-CHOISIR'],
    ['une.autre@exemple.com',     'A-CHOISIR']
  ];
  v_mail text; v_mdp text; v_id uuid; v_faits integer := 0; i integer;
begin
  for i in 1 .. array_length(v_comptes, 1) loop
    v_mail := lower(trim(v_comptes[i][1]));
    v_mdp  := v_comptes[i][2];

    --  On passe en silence les lignes d'exemple laissées en place.
    if v_mdp = 'A-CHOISIR' then
      raise notice 'ignoré : % (mot de passe non choisi)', v_mail;
      continue;
    end if;
    if length(v_mdp) < 8 then
      raise exception 'Mot de passe trop court pour % : 8 caractères au moins.', v_mail;
    end if;

    select id into v_id from auth.users where lower(email) = v_mail;
    if v_id is null then
      raise notice 'ignoré : aucun compte pour % — cette personne doit '
                   'créer son accès depuis l''application.', v_mail;
      continue;
    end if;

    update auth.users
       set encrypted_password = extensions.crypt(v_mdp, extensions.gen_salt('bf')),
           --  Un compte né d'un lien magique peut n'avoir jamais été
           --  confirmé : sans cela, la connexion par mot de passe est
           --  refusée.
           email_confirmed_at = coalesce(email_confirmed_at, now()),
           updated_at = now()
     where id = v_id;

    v_faits := v_faits + 1;
    raise notice 'mot de passe posé pour %', v_mail;
  end loop;

  raise notice '% compte(s) traité(s).', v_faits;
end $$;

-- ------------------------------------------------------------ contrôle
--  Qui a un mot de passe, qui n'en a pas, pour toute l'équipe.
select u.email,
       (u.encrypted_password is not null and u.encrypted_password <> '') as a_un_mot_de_passe,
       (u.email_confirmed_at is not null) as confirme,
       m.role
  from auth.users u
  left join profils p on p.id = u.id
  left join membres m on m.profil_id = p.id
 order by u.created_at;
