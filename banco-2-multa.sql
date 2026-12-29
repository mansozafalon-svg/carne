-- Carnê: MULTA por atraso
-- Prazo de cada parcela: dia do vencimento até 13h (segunda a sexta) ou 12h (sábado e feriado). Domingo passa para segunda.
-- Passou do prazo sem pagar: soma a MULTA uma vez só. Não vale para prazos que venceram antes de a regra (ou a parcela) existir.
begin;

alter table privado.parcelas
  add column if not exists multa bigint not null default 0 check (multa between 0 and 10000000),
  add column if not exists multa_st text not null default '' check (multa_st in ('', 'prazo', 'perdoada')),
  add column if not exists criada timestamptz not null default now();
alter table privado.estado
  add column if not exists multa_valor bigint not null default 5000 check (multa_valor between 1 and 10000000),
  add column if not exists multa_ligada boolean not null default true,
  add column if not exists multa_desde timestamptz not null default now(),
  add column if not exists hora_semana int not null default 13 check (hora_semana between 1 and 23),
  add column if not exists hora_sabado int not null default 12 check (hora_sabado between 1 and 23);
create table if not exists privado.feriados (d date primary key, nome text not null check (length(nome) between 1 and 60));
alter table privado.feriados enable row level security;
insert into privado.feriados (d, nome) values
  ('2026-01-01','Confraternização Universal'), ('2026-04-03','Sexta-feira Santa'), ('2026-04-21','Tiradentes'), ('2026-05-01','Dia do Trabalho'), ('2026-09-07','Independência'),
  ('2026-10-12','Nossa Senhora Aparecida'), ('2026-11-02','Finados'), ('2026-11-15','Proclamação da República'), ('2026-11-20','Consciência Negra'), ('2026-12-25','Natal'),
  ('2027-01-01','Confraternização Universal'), ('2027-03-26','Sexta-feira Santa'), ('2027-04-21','Tiradentes'), ('2027-05-01','Dia do Trabalho'), ('2027-09-07','Independência'),
  ('2027-10-12','Nossa Senhora Aparecida'), ('2027-11-02','Finados'), ('2027-11-15','Proclamação da República'), ('2027-11-20','Consciência Negra'), ('2027-12-25','Natal'),
  ('2028-01-01','Confraternização Universal'), ('2028-04-14','Sexta-feira Santa'), ('2028-04-21','Tiradentes'), ('2028-05-01','Dia do Trabalho'), ('2028-09-07','Independência'),
  ('2028-10-12','Nossa Senhora Aparecida'), ('2028-11-02','Finados'), ('2028-11-15','Proclamação da República'), ('2028-11-20','Consciência Negra'), ('2028-12-25','Natal'),
  ('2029-01-01','Confraternização Universal'), ('2029-03-30','Sexta-feira Santa'), ('2029-04-21','Tiradentes'), ('2029-05-01','Dia do Trabalho'), ('2029-09-07','Independência'),
  ('2029-10-12','Nossa Senhora Aparecida'), ('2029-11-02','Finados'), ('2029-11-15','Proclamação da República'), ('2029-11-20','Consciência Negra'), ('2029-12-25','Natal'),
  ('2030-01-01','Confraternização Universal'), ('2030-04-19','Sexta-feira Santa'), ('2030-04-21','Tiradentes'), ('2030-05-01','Dia do Trabalho'), ('2030-09-07','Independência'),
  ('2030-10-12','Nossa Senhora Aparecida'), ('2030-11-02','Finados'), ('2030-11-15','Proclamação da República'), ('2030-11-20','Consciência Negra'), ('2030-12-25','Natal'),
  ('2031-01-01','Confraternização Universal'), ('2031-04-11','Sexta-feira Santa'), ('2031-04-21','Tiradentes'), ('2031-05-01','Dia do Trabalho'), ('2031-09-07','Independência'),
  ('2031-10-12','Nossa Senhora Aparecida'), ('2031-11-02','Finados'), ('2031-11-15','Proclamação da República'), ('2031-11-20','Consciência Negra'), ('2031-12-25','Natal'),
  ('2032-01-01','Confraternização Universal'), ('2032-03-26','Sexta-feira Santa'), ('2032-04-21','Tiradentes'), ('2032-05-01','Dia do Trabalho'), ('2032-09-07','Independência'),
  ('2032-10-12','Nossa Senhora Aparecida'), ('2032-11-02','Finados'), ('2032-11-15','Proclamação da República'), ('2032-11-20','Consciência Negra'), ('2032-12-25','Natal')
on conflict do nothing;

create or replace function privado.prazo(p date) returns timestamptz language sql stable set search_path = '' as $$
  select (x.dia + make_interval(hours => case when extract(dow from x.dia) = 6 or exists (select 1 from privado.feriados f where f.d = x.dia) then e.hora_sabado else e.hora_semana end)) at time zone 'America/Sao_Paulo'
    from (select case when extract(dow from p) = 0 then p + 1 else p end as dia) x, privado.estado e $$;

create or replace function privado.reais(c bigint) returns text language sql immutable set search_path = '' as
$$ select 'R$ ' || (c / 100)::text || ',' || lpad((c % 100)::text, 2, '0') $$;

create or replace function privado.aplica_multas() returns void language plpgsql security definer set search_path = '' as $$
declare r record; e privado.estado;
begin
  select * into e from privado.estado;
  if not e.multa_ligada then return; end if;
  for r in
    update privado.parcelas p set multa = e.multa_valor
     where p.st <> 'pago' and p.multa = 0 and p.multa_st = '' and p.d <= (now() at time zone 'America/Sao_Paulo')::date
       and privado.prazo(p.d) < now() and privado.prazo(p.d) >= greatest(p.criada, e.multa_desde)
    returning p.carne, p.d
  loop
    perform privado.anota('Sistema', 'somou MULTA de ' || privado.reais(e.multa_valor) || ' em uma parcela de '
      || (select c.dados ->> 'nome' from privado.carnes k join privado.clientes c on c.id = k.cliente where k.id = r.carne) || ' (' || to_char(r.d, 'DD/MM/YYYY') || ')');
  end loop;
end $$;

create or replace function public.carne_tudo(p_token text, p_versao bigint default 0) returns jsonb language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); e privado.estado;
begin
  perform privado.aplica_multas();
  select * into e from privado.estado;
  if e.versao = p_versao then return jsonb_build_object('versao', e.versao); end if;
  return jsonb_build_object('versao', e.versao, 'eu', jsonb_build_object('id', a.id, 'nome', a.nome, 'papel', a.papel),
    'regra', jsonb_build_object('valor', e.multa_valor, 'ligada', e.multa_ligada, 'hs', e.hora_semana, 'hf', e.hora_sabado,
      'fer', (select coalesce(jsonb_object_agg(f.d, f.nome), '{}') from privado.feriados f)),
    'cli', (select coalesce(jsonb_object_agg(id, dados || jsonb_build_object('criado', extract(epoch from criado))), '{}') from privado.clientes),
    'car', (select coalesce(jsonb_object_agg(c.id, jsonb_build_object('cli', c.cliente, 'desc', c.descricao, 'total', c.total, 'criado', extract(epoch from c.criado),
      'parc', (select coalesce(jsonb_object_agg(p.chave, jsonb_build_object('v', p.v, 'd', p.d, 'st', p.st, 'pd', coalesce(p.pd::text, ''), 'pv', coalesce(p.pv, 0), 'forma', p.forma, 'nota', p.nota, 'por', coalesce(p.por, ''),
        'mt', p.multa, 'ms', p.multa_st)), '{}') from privado.parcelas p where p.carne = c.id))), '{}') from privado.carnes c));
end $$;

create or replace function public.carne_salvar_parcela(p_token text, p_carne uuid, p_chave text, p_dados jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); o privado.parcelas; j jsonb; r record; nm text; s text; ms text; mt bigint;
begin
  select * into o from privado.parcelas where carne = p_carne and chave = p_chave for update;
  j := coalesce(to_jsonb(o), '{}') || p_dados;
  s := coalesce(j ->> 'st', '');
  mt := case when o.carne is not null then o.multa when a.papel = 'master' then coalesce(nullif(p_dados ->> 'mt', '')::bigint, 0) else 0 end;
  ms := coalesce(p_dados ->> 'ms', o.multa_st, '');
  if ms = 'prazo' and s <> 'pago' then ms := ''; end if;
  if (ms = 'perdoada') <> (coalesce(o.multa_st, '') = 'perdoada') and a.papel <> 'master' then raise exception 'SO_MASTER'; end if;
  select nullif(j ->> 'v', '')::bigint v, nullif(j ->> 'd', '')::date d, nullif(j ->> 'pd', '')::date pd, nullif(j ->> 'pv', '')::bigint pv into r;
  insert into privado.parcelas (carne, chave, v, d, st, pd, pv, forma, nota, por, multa, multa_st)
    values (p_carne, p_chave, r.v, r.d, s, case when s = 'pago' then r.pd end, case when s = 'pago' then r.pv end,
      case when s = 'pago' then left(coalesce(j ->> 'forma', ''), 30) else '' end, left(coalesce(j ->> 'nota', ''), 140), a.nome, mt, ms)
    on conflict (carne, chave) do update set v = excluded.v, d = excluded.d, st = excluded.st, pd = excluded.pd, pv = excluded.pv, forma = excluded.forma, nota = excluded.nota, multa_st = excluded.multa_st,
      por = case when excluded.st is distinct from privado.parcelas.st then excluded.por else privado.parcelas.por end;
  select c.dados ->> 'nome' into nm from privado.carnes k join privado.clientes c on c.id = k.cliente where k.id = p_carne;
  perform privado.anota(a.nome, case when o.carne is null then 'adicionou uma parcela de ' when s = 'pago' and o.st <> 'pago' then 'marcou como paga uma parcela de '
    when o.st = 'pago' and s <> 'pago' then 'desmarcou o pagamento de uma parcela de ' when ms = 'perdoada' and o.multa_st <> 'perdoada' then 'perdoou a MULTA de uma parcela de '
    when o.multa_st = 'perdoada' and ms <> 'perdoada' then 'voltou a cobrar a MULTA de uma parcela de ' when s = 'atraso' and o.st <> 'atraso' then 'marcou em atraso uma parcela de ' else 'mudou uma parcela de ' end
    || nm || ' (' || to_char(r.d, 'DD/MM/YYYY') || ')' || case when s = 'pago' and o.st is distinct from 'pago' and mt > 0 then case ms when 'prazo' then ', dentro do prazo, sem MULTA' when '' then ', com MULTA' else '' end else '' end);
end $$;

-- soma a MULTA à mão em parcela que já estava atrasada antes da regra
create or replace function public.carne_por_multa(p_token text, p_carne uuid, p_chave text) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); p privado.parcelas; val bigint;
begin
  select multa_valor into val from privado.estado;
  update privado.parcelas x set multa = val where x.carne = p_carne and x.chave = p_chave and x.st <> 'pago' and x.multa = 0 and privado.prazo(x.d) < now() returning * into p;
  if p.carne is null then raise exception 'INVALIDO'; end if;
  perform privado.anota(a.nome, 'somou MULTA de ' || privado.reais(val) || ' em uma parcela de ' || (select c.dados ->> 'nome' from privado.carnes k join privado.clientes c on c.id = k.cliente where k.id = p_carne) || ' (' || to_char(p.d, 'DD/MM/YYYY') || ')');
end $$;

-- só o master muda a regra. Mudou, ela vale dali para a frente
create or replace function public.carne_regra(p_token text, p_ligada boolean, p_valor bigint, p_hs int, p_hf int) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token);
begin
  if a.papel <> 'master' then raise exception 'SO_MASTER'; end if;
  perform privado.aplica_multas();
  update privado.estado set multa_ligada = p_ligada, multa_valor = p_valor, hora_semana = p_hs, hora_sabado = p_hf, multa_desde = now() where id;
  perform privado.anota(a.nome, case when p_ligada then 'definiu a MULTA em ' || privado.reais(p_valor) || ', prazo até ' || p_hs || 'h (seg a sex) e ' || p_hf || 'h (sáb e feriado)' else 'desligou a MULTA automática' end);
end $$;

create or replace function public.carne_feriado(p_token text, p_dia date, p_nome text) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token);
begin
  if a.papel <> 'master' then raise exception 'SO_MASTER'; end if;
  if coalesce(trim(p_nome), '') = '' then delete from privado.feriados where d = p_dia;
  else insert into privado.feriados (d, nome) values (p_dia, left(trim(p_nome), 60)) on conflict (d) do update set nome = excluded.nome; end if;
  perform privado.anota(a.nome, case when coalesce(trim(p_nome), '') = '' then 'tirou o feriado de ' else 'incluiu o feriado de ' end || to_char(p_dia, 'DD/MM/YYYY'));
end $$;

revoke all on all tables in schema privado from public, anon, authenticated;
revoke all on all functions in schema privado from public, anon, authenticated;
do $$ declare f regprocedure; begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'carne\_%' loop
    execute format('revoke all on function %s from public, authenticated', f);
    execute format('grant execute on function %s to anon', f);
  end loop; end $$;

commit;
