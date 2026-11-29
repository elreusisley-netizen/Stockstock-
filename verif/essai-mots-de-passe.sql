-- =====================================================================
--  Essais de la migration 9.
--
--  L'essentiel n'est pas que ça marche, c'est ce que ça refuse : un
--  administrateur qui poserait un mot de passe sur le compte du
--  propriétaire prendrait sa place, et la propriété ne se vole pas.
-- =====================================================================
\set ON_ERROR_STOP on

do $$ begin create role cli nologin; exception when duplicate_object then null; end $$;
grant usage on schema public, auth to cli;
grant select, insert, update, delete on all tables in schema public to cli;
grant usage, select on all sequences in schema public to cli;
grant execute on all functions in schema public, auth to cli;

insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'patron@client.fr'),
  ('22222222-2222-2222-2222-222222222222', 'adjoint@client.fr'),
  ('44444444-4444-4444-4444-444444444444', 'vendeuse@boutique.cd'),
  ('77777777-7777-7777-7777-777777777777', 'etranger@ailleurs.fr')
on conflict (id) do nothing;

create or replace function essai(libelle text, reussi boolean)
returns void language plpgsql as $$
begin
  if reussi then raise notice 'ok    %', libelle;
  else raise exception 'ÉCHEC %', libelle; end if;
end $$;

--  Le mot de passe est-il bien celui-là ?
create or replace function mdp_vaut(p_mail text, p_mdp text)
returns boolean language sql stable as $$
  select encrypted_password = extensions.crypt(p_mdp, encrypted_password)
    from auth.users where email = p_mail;
$$;

-- --------------------------------------------- mise en place
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
select creer_organisation('Boutique Kinshasa');

do $$ declare org uuid; begin
  select id into org from organisations limit 1;
  perform inviter(org, 'adjoint@client.fr', 'admin');
  perform inviter(org, 'vendeuse@boutique.cd', 'vendeur');
end $$;

select set_config('test.uid', '22222222-2222-2222-2222-222222222222', false);
select set_config('test.jwt', '{"email":"adjoint@client.fr"}', false);
select rejoindre_par_invitation();

select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
select rejoindre_par_invitation();

-- =====================================================================
--  1. le patron pose un mot de passe à sa vendeuse
-- =====================================================================
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);

do $$
begin
  perform essai('la vendeuse n''a pas encore de mot de passe',
                (select encrypted_password is null from auth.users
                  where email = 'vendeuse@boutique.cd'));

  perform definir_mot_de_passe('44444444-4444-4444-4444-444444444444', 'bonjour2026');

  perform essai('elle en a un maintenant',
                (select encrypted_password is not null from auth.users
                  where email = 'vendeuse@boutique.cd'));
  perform essai('et c''est bien celui qui a été posé',
                mdp_vaut('vendeuse@boutique.cd', 'bonjour2026'));
  perform essai('ce n''est pas n''importe lequel',
                not mdp_vaut('vendeuse@boutique.cd', 'autrechose1'));
  perform essai('le compte est confirmé, sinon la connexion échouerait',
                (select email_confirmed_at is not null from auth.users
                  where email = 'vendeuse@boutique.cd'));
  perform essai('l''emploi est inscrit au journal',
                (select count(*) from journal
                  where entite = 'acces'
                    and entite_id = '44444444-4444-4444-4444-444444444444') = 1);
  perform essai('le journal ne contient pas le mot de passe',
                (select count(*) from journal where diff::text like '%bonjour2026%') = 0);
end $$;

-- =====================================================================
--  2. ce qui est refusé
-- =====================================================================
do $$
begin
  --  trop court
  begin
    perform definir_mot_de_passe('44444444-4444-4444-4444-444444444444', 'court');
    raise exception 'ÉCHEC un mot de passe trop court est passé';
  exception when others then
    if sqlerrm like '%8 caractères%' then raise notice 'ok    un mot de passe trop court est refusé';
    else raise; end if;
  end;

  --  quelqu'un qui n'est pas de l'équipe
  begin
    perform definir_mot_de_passe('77777777-7777-7777-7777-777777777777', 'bonjour2026');
    raise exception 'ÉCHEC un étranger à l''entreprise est passé';
  exception when others then
    if sqlerrm like '%administres%' then raise notice 'ok    on ne touche pas à quelqu''un d''une autre entreprise';
    else raise; end if;
  end;

  perform essai('et son compte est intact',
                (select encrypted_password is null from auth.users
                  where email = 'etranger@ailleurs.fr'));
end $$;

-- =====================================================================
--  3. la propriété ne se vole pas
--     Un administrateur ne doit pas pouvoir prendre la place du patron.
-- =====================================================================
select set_config('test.uid', '22222222-2222-2222-2222-222222222222', false);
select set_config('test.jwt', '{"email":"adjoint@client.fr"}', false);

do $$
begin
  perform essai('l''adjoint est bien administrateur',
                est_admin((select id from organisations limit 1)));

  --  il peut servir la vendeuse
  perform definir_mot_de_passe('44444444-4444-4444-4444-444444444444', 'autremotdepasse');
  perform essai('un administrateur peut dépanner une vendeuse',
                mdp_vaut('vendeuse@boutique.cd', 'autremotdepasse'));

  --  mais pas le patron
  begin
    perform definir_mot_de_passe('11111111-1111-1111-1111-111111111111', 'jeprendslaplace');
    raise exception 'ÉCHEC un administrateur a pu changer le mot de passe du propriétaire';
  exception when others then
    if sqlerrm like '%propriétaire%' then
      raise notice 'ok    un administrateur ne peut pas changer le mot de passe du propriétaire';
    else raise; end if;
  end;

  perform essai('le compte du patron est intact',
                (select encrypted_password is null from auth.users
                  where email = 'patron@client.fr'));
end $$;

-- =====================================================================
--  4. le propriétaire, lui, peut changer le sien
-- =====================================================================
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
do $$
begin
  perform definir_mot_de_passe('11111111-1111-1111-1111-111111111111', 'monpropremdp');
  perform essai('le propriétaire peut changer le sien',
                mdp_vaut('patron@client.fr', 'monpropremdp'));
end $$;

-- =====================================================================
--  5. une vendeuse ne pose de mot de passe à personne
-- =====================================================================
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', false);
select set_config('test.jwt', '{"email":"vendeuse@boutique.cd"}', false);
do $$
begin
  begin
    perform definir_mot_de_passe('22222222-2222-2222-2222-222222222222', 'jemenempare');
    raise exception 'ÉCHEC une vendeuse a pu poser un mot de passe';
  exception when others then
    if sqlerrm like '%administres%' then
      raise notice 'ok    une vendeuse ne peut poser de mot de passe à personne';
    else raise; end if;
  end;

  --  pas même le sien par cette porte : elle passe par l'application
  begin
    perform definir_mot_de_passe('44444444-4444-4444-4444-444444444444', 'lemien2026');
    raise exception 'ÉCHEC une vendeuse est passée par la porte des administrateurs';
  exception when others then
    if sqlerrm like '%administres%' then
      raise notice 'ok    elle change le sien par l''application, pas par ici';
    else raise; end if;
  end;
end $$;

-- =====================================================================
--  6. savoir qui peut entrer
-- =====================================================================
do $$
declare n integer;
begin
  --  la vendeuse n'a pas le droit de lire cette liste
  select count(*) into n from acces_etablis((select id from organisations limit 1));
  perform essai('une vendeuse ne voit pas qui a un mot de passe', n = 0);
end $$;

select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select set_config('test.jwt', '{"email":"patron@client.fr"}', false);
do $$
declare org uuid;
begin
  select id into org from organisations limit 1;
  perform essai('le patron voit les trois membres',
                (select count(*) from acces_etablis(org)) = 3);
  --  À ce stade la vendeuse et le patron en ont un ; l'adjoint, non :
  --  c'est exactement le cas que l'écran d'équipe doit savoir montrer.
  perform essai('deux comptes ont un mot de passe',
                (select count(*) from acces_etablis(org) where a_un_mot_de_passe) = 2);
  perform essai('et celui qui n''en a pas est signalé',
                (select profil_id from acces_etablis(org) where not a_un_mot_de_passe)
                  = '22222222-2222-2222-2222-222222222222');

  --  une fois dépanné, la liste suit
  perform definir_mot_de_passe('22222222-2222-2222-2222-222222222222', 'ladjoint2026');
  perform essai('après dépannage, les trois peuvent entrer',
                (select count(*) from acces_etablis(org) where a_un_mot_de_passe) = 3);
end $$;

-- =====================================================================
--  7. rien d'autre n'a bougé
-- =====================================================================
do $$
begin
  perform essai('les rôles sont intacts',
                (select count(*) from membres where role = 'admin') = 2
            and (select count(*) from membres where role = 'vendeur') = 1);
  perform essai('personne n''a été désactivé',
                (select count(*) from membres where not actif) = 0);
  perform essai('l''étranger n''est membre de rien',
                (select count(*) from membres
                  where profil_id = '77777777-7777-7777-7777-777777777777') = 0);
end $$;

select 'essais mots de passe terminés' as resultat,
       (select count(*) from membres) as membres,
       (select count(*) from journal where entite = 'acces') as traces;
