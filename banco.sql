-- Carnê do Lucas e do Isaque: banco de dados
-- As tabelas ficam no esquema "privado", que a internet não enxerga.
-- O site só conversa com o banco pelas funções carne_*, e toda função confere a sessão de quem chamou.
begin;

create extension if not exists pgcrypto with schema extensions;
create schema if not exists privado;
revoke all on schema privado from public, anon, authenticated;

create table privado.acessos (
  id text primary key, nome text not null, papel text not null check (papel in ('master','adm')),
  chave text, codigo text, codigo_ate timestamptz
);
create table privado.sessoes (
  token text primary key, acesso text not null references privado.acessos on delete cascade,
  criada timestamptz not null default now(), expira timestamptz not null default now() + interval '30 days'
);
create table privado.tentativas (id bigserial primary key, acesso text not null, ip text not null, quando timestamptz not null default now());
create index on privado.tentativas (acesso, quando);
create table privado.clientes (
  id uuid primary key, dados jsonb not null check (jsonb_typeof(dados) = 'object' and pg_column_size(dados) < 16000), criado timestamptz not null default now()
);
create table privado.carnes (
  id uuid primary key, cliente uuid not null references privado.clientes on delete cascade,
  descricao text not null default '' check (length(descricao) <= 100), total bigint not null check (total between 0 and 100000000000),
  criado timestamptz not null default now()
);
create index on privado.carnes (cliente);
create table privado.parcelas (
  carne uuid not null references privado.carnes on delete cascade, chave text not null check (chave ~ '^p\d{3}$'),
  v bigint not null check (v between 1 and 100000000000), d date not null, st text not null default '' check (st in ('','pago','atraso')),
  pd date, pv bigint check (pv between 0 and 100000000000), forma text not null default '' check (length(forma) <= 30),
  nota text not null default '' check (length(nota) <= 140), por text, primary key (carne, chave),
  check (st <> 'pago' or (pd is not null and pv > 0))
);
create table privado.historico (id bigserial primary key, quando timestamptz not null default now(), quem text not null, texto text not null);
create table privado.estado (id boolean primary key default true check (id), versao bigint not null default 1);
insert into privado.estado default values;
insert into privado.acessos (id, nome, papel) values ('lucas','Lucas','master'), ('isaque','Isaque','adm');

alter table privado.acessos enable row level security;
alter table privado.sessoes enable row level security;
alter table privado.tentativas enable row level security;
alter table privado.clientes enable row level security;
alter table privado.carnes enable row level security;
alter table privado.parcelas enable row level security;
alter table privado.historico enable row level security;
alter table privado.estado enable row level security;

-- ---------- peças internas ----------
create function privado.embaralha(t text) returns text language sql immutable set search_path = '' as
$$ select encode(sha256(convert_to(t, 'UTF8')), 'hex') $$;

create function privado.quem(p_token text) returns privado.acessos language plpgsql security definer set search_path = '' as $$
declare a privado.acessos;
begin
  select x.* into a from privado.sessoes s join privado.acessos x on x.id = s.acesso
   where s.token = privado.embaralha(coalesce(p_token, '')) and s.expira > now();
  if a.id is null then raise exception 'SESSAO'; end if;
  return a;
end $$;

create function privado.anota(p_quem text, p_texto text) returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into privado.historico (quem, texto) values (p_quem, left(p_texto, 300));
  update privado.estado set versao = versao + 1 where id;
end $$;

create function privado.abre_sessao(p_acesso text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare t text := encode(extensions.gen_random_bytes(32), 'hex'); a privado.acessos;
begin
  delete from privado.sessoes where expira < now();
  insert into privado.sessoes (token, acesso) values (privado.embaralha(t), p_acesso);
  select * into a from privado.acessos where id = p_acesso;
  return jsonb_build_object('token', t, 'id', a.id, 'nome', a.nome, 'papel', a.papel);
end $$;

create function privado.ip() returns text language sql stable set search_path = '' as $$
  select coalesce(nullif(current_setting('request.headers', true), '')::jsonb ->> 'cf-connecting-ip',
    split_part(nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-forwarded-for', ',', 1), '-') $$;

-- trava contra adivinhação: 6 erros por aparelho em 15 min, 40 erros por pessoa em 1 hora
create function privado.travado(p_acesso text) returns boolean language sql stable security definer set search_path = '' as $$
  select (select count(*) from privado.tentativas where acesso = p_acesso and ip = privado.ip() and quando > now() - interval '15 minutes') >= 6
      or (select count(*) from privado.tentativas where acesso = p_acesso and quando > now() - interval '1 hour') >= 40 $$;

create function privado.errou(p_acesso text) returns void language plpgsql security definer set search_path = '' as $$
begin
  delete from privado.tentativas where quando < now() - interval '1 day';
  insert into privado.tentativas (acesso, ip) values (p_acesso, privado.ip());
end $$;

create function privado.chave_fraca(p_acesso text, p_chave text) returns boolean language sql immutable set search_path = '' as $$
  select length(coalesce(p_chave, '')) < 8 or length(p_chave) > 64 or p_chave !~ '[A-Za-z]' or p_chave !~ '[0-9]' or lower(p_chave) like '%' || p_acesso || '%' $$;

create function privado.novo_codigo(p_acesso text) returns text language plpgsql security definer set search_path = '' as $$
declare c text := upper(encode(extensions.gen_random_bytes(5), 'hex'));
begin
  update privado.acessos set codigo = privado.embaralha(c), codigo_ate = now() + interval '7 days' where id = p_acesso;
  return c;
end $$;

-- ---------- entrada ----------
-- as respostas de erro voltam como dado, e não como exceção, para a contagem de tentativas ficar gravada
create function public.carne_entrar(p_quem text, p_chave text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare a privado.acessos;
begin
  select * into a from privado.acessos where id = p_quem;
  if a.id is null then return jsonb_build_object('erro', 'CHAVE'); end if;
  if privado.travado(a.id) then return jsonb_build_object('erro', 'TRAVADO'); end if;
  if a.chave is null then return jsonb_build_object('erro', 'SEM_CHAVE'); end if;
  if a.chave <> extensions.crypt(left(coalesce(p_chave, ''), 64), a.chave) then
    perform privado.errou(a.id); return jsonb_build_object('erro', 'CHAVE');
  end if;
  return privado.abre_sessao(a.id);
end $$;

create function public.carne_criar_chave(p_quem text, p_codigo text, p_chave text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare a privado.acessos;
begin
  select * into a from privado.acessos where id = p_quem;
  if a.id is null then return jsonb_build_object('erro', 'CODIGO'); end if;
  if privado.travado(a.id) then return jsonb_build_object('erro', 'TRAVADO'); end if;
  if a.codigo is null or a.codigo_ate < now() or a.codigo <> privado.embaralha(upper(regexp_replace(coalesce(p_codigo, ''), '[^0-9A-Za-z]', '', 'g'))) then
    perform privado.errou(a.id); return jsonb_build_object('erro', 'CODIGO');
  end if;
  if privado.chave_fraca(a.id, p_chave) then return jsonb_build_object('erro', 'FRACA'); end if;
  update privado.acessos set chave = extensions.crypt(p_chave, extensions.gen_salt('bf', 10)), codigo = null, codigo_ate = null where id = a.id;
  delete from privado.sessoes where acesso = a.id;
  perform privado.anota(a.nome, 'criou a chave de acesso');
  return privado.abre_sessao(a.id);
end $$;

create function public.carne_sair(p_token text) returns void language sql security definer set search_path = '' as
$$ delete from privado.sessoes where token = privado.embaralha(coalesce(p_token, '')) $$;

-- o master gera código para qualquer pessoa; o adm, só para trocar a própria chave
create function public.carne_gerar_codigo(p_token text, p_quem text) returns text language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); b privado.acessos;
begin
  if a.papel <> 'master' and p_quem is distinct from a.id then raise exception 'SO_MASTER'; end if;
  select * into b from privado.acessos where id = p_quem;
  if b.id is null then raise exception 'INVALIDO'; end if;
  perform privado.anota(a.nome, 'gerou um código de acesso para ' || b.nome);
  return privado.novo_codigo(b.id);
end $$;

-- só o master: corta o acesso da outra pessoa na hora
create function public.carne_cortar(p_token text, p_quem text) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token);
begin
  if a.papel <> 'master' then raise exception 'SO_MASTER'; end if;
  if p_quem = a.id then raise exception 'INVALIDO'; end if;
  update privado.acessos set chave = null, codigo = null where id = p_quem;
  delete from privado.sessoes where acesso = p_quem;
  perform privado.anota(a.nome, 'cortou o acesso de ' || p_quem);
end $$;

create function public.carne_acessos(p_token text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token);
begin
  if a.papel <> 'master' then raise exception 'SO_MASTER'; end if;
  return jsonb_build_object(
    'acessos', (select jsonb_agg(jsonb_build_object('id', x.id, 'nome', x.nome, 'papel', x.papel, 'ativo', x.chave is not null, 'codigo', x.codigo is not null and x.codigo_ate > now()) order by x.papel desc) from privado.acessos x),
    'historico', (select coalesce(jsonb_agg(jsonb_build_object('quando', h.quando, 'quem', h.quem, 'texto', h.texto) order by h.id desc), '[]') from (select * from privado.historico order by id desc limit 60) h));
end $$;

-- ---------- dados ----------
create function public.carne_tudo(p_token text, p_versao bigint default 0) returns jsonb language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); ver bigint;
begin
  select versao into ver from privado.estado;
  if ver = p_versao then return jsonb_build_object('versao', ver); end if;
  return jsonb_build_object('versao', ver, 'eu', jsonb_build_object('id', a.id, 'nome', a.nome, 'papel', a.papel),
    'cli', (select coalesce(jsonb_object_agg(id, dados || jsonb_build_object('criado', extract(epoch from criado))), '{}') from privado.clientes),
    'car', (select coalesce(jsonb_object_agg(c.id, jsonb_build_object('cli', c.cliente, 'desc', c.descricao, 'total', c.total, 'criado', extract(epoch from c.criado),
      'parc', (select coalesce(jsonb_object_agg(p.chave, jsonb_build_object('v', p.v, 'd', p.d, 'st', p.st, 'pd', coalesce(p.pd::text, ''), 'pv', coalesce(p.pv, 0), 'forma', p.forma, 'nota', p.nota, 'por', coalesce(p.por, ''))), '{}') from privado.parcelas p where p.carne = c.id))), '{}') from privado.carnes c));
end $$;

create function public.carne_salvar_cliente(p_token text, p_id uuid, p_dados jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); d jsonb; novo boolean;
begin
  select jsonb_object_agg(k, left(coalesce(p_dados ->> k, ''), case when k = 'obs' then 2000 else 160 end)) into d
    from unnest(array['nome','fone','doc','email','nasc','ender','cidade','resp','indic','obs']) k;
  if trim(d ->> 'nome') = '' then raise exception 'INVALIDO'; end if;
  novo := not exists (select 1 from privado.clientes where id = p_id);
  insert into privado.clientes (id, dados) values (p_id, d) on conflict (id) do update set dados = excluded.dados;
  perform privado.anota(a.nome, case when novo then 'cadastrou ' else 'editou os dados de ' end || (d ->> 'nome'));
end $$;

create function public.carne_salvar_parcela(p_token text, p_carne uuid, p_chave text, p_dados jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); o privado.parcelas; j jsonb; r record; nm text; s text;
begin
  select * into o from privado.parcelas where carne = p_carne and chave = p_chave for update;
  j := coalesce(to_jsonb(o), '{}') || p_dados;
  s := coalesce(j ->> 'st', '');
  select nullif(j ->> 'v', '')::bigint v, nullif(j ->> 'd', '')::date d, nullif(j ->> 'pd', '')::date pd, nullif(j ->> 'pv', '')::bigint pv into r;
  insert into privado.parcelas (carne, chave, v, d, st, pd, pv, forma, nota, por)
    values (p_carne, p_chave, r.v, r.d, s, case when s = 'pago' then r.pd end, case when s = 'pago' then r.pv end,
      case when s = 'pago' then left(coalesce(j ->> 'forma', ''), 30) else '' end, left(coalesce(j ->> 'nota', ''), 140), a.nome)
    on conflict (carne, chave) do update set v = excluded.v, d = excluded.d, st = excluded.st, pd = excluded.pd, pv = excluded.pv, forma = excluded.forma, nota = excluded.nota,
      por = case when excluded.st is distinct from privado.parcelas.st then excluded.por else privado.parcelas.por end;
  select c.dados ->> 'nome' into nm from privado.carnes k join privado.clientes c on c.id = k.cliente where k.id = p_carne;
  perform privado.anota(a.nome, case when o.carne is null then 'adicionou uma parcela de ' when s = 'pago' and o.st <> 'pago' then 'marcou como paga uma parcela de '
    when o.st = 'pago' and s <> 'pago' then 'desmarcou o pagamento de uma parcela de ' when s = 'atraso' and o.st <> 'atraso' then 'marcou em atraso uma parcela de ' else 'mudou uma parcela de ' end
    || nm || ' (' || to_char(r.d, 'DD/MM/YYYY') || ')');
end $$;

create function public.carne_salvar_carne(p_token text, p_id uuid, p_cliente uuid, p_desc text, p_total bigint, p_parcelas jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); nm text; n int;
begin
  select count(*) into n from jsonb_object_keys(p_parcelas);
  if n < 1 or n > 120 then raise exception 'INVALIDO'; end if;
  insert into privado.carnes (id, cliente, descricao, total) values (p_id, p_cliente, left(coalesce(p_desc, ''), 100), p_total);
  insert into privado.parcelas (carne, chave, v, d, st, pd, pv, por)
    select p_id, e.key, (e.value ->> 'v')::bigint, (e.value ->> 'd')::date, coalesce(e.value ->> 'st', ''),
      case when e.value ->> 'st' = 'pago' then (e.value ->> 'pd')::date end, case when e.value ->> 'st' = 'pago' then (e.value ->> 'pv')::bigint end, a.nome
    from jsonb_each(p_parcelas) e;
  select dados ->> 'nome' into nm from privado.clientes where id = p_cliente;
  perform privado.anota(a.nome, 'montou um carnê de ' || n || 'x para ' || nm);
end $$;

-- só o master apaga
create function public.carne_excluir(p_token text, p_tipo text, p_id uuid, p_chave text default null) returns void language plpgsql security definer set search_path = '' as $$
declare a privado.acessos := privado.quem(p_token); nm text;
begin
  if a.papel <> 'master' then raise exception 'SO_MASTER'; end if;
  if p_tipo = 'cliente' then
    delete from privado.clientes where id = p_id returning dados ->> 'nome' into nm;
    perform privado.anota(a.nome, 'excluiu o cliente ' || coalesce(nm, '?'));
  else
    select c.dados ->> 'nome' into nm from privado.carnes k join privado.clientes c on c.id = k.cliente where k.id = p_id;
    if p_tipo = 'carne' then delete from privado.carnes where id = p_id;
    elsif p_tipo = 'parcela' then delete from privado.parcelas where carne = p_id and chave = p_chave;
    else raise exception 'INVALIDO'; end if;
    perform privado.anota(a.nome, 'excluiu ' || case p_tipo when 'carne' then 'um carnê de ' else 'uma parcela de ' end || coalesce(nm, '?'));
  end if;
end $$;

-- ---------- permissões ----------
revoke all on all tables in schema privado from public, anon, authenticated;
revoke all on all functions in schema privado from public, anon, authenticated;
do $$ declare f regprocedure; begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'carne\_%' loop
    execute format('revoke all on function %s from public, authenticated', f);
    execute format('grant execute on function %s to anon', f);
  end loop; end $$;

commit;
