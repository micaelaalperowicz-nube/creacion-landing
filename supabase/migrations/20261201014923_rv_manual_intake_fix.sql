-- BASELINE: copia literal de la migración ya aplicada (version 20261201014923). NO volver a ejecutar.
-- Reemplazada a su vez por 20261201014940 (ambigüedad de la variable phone).
CREATE OR REPLACE FUNCTION public.rv_manual_lead(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare actor uuid; actor_role text; cid uuid; lid uuid; phone text; k uuid; src text; test boolean; nm text; company text; equip text; owner uuid;
begin
select id,role into actor,actor_role from public.team_members where user_id=(select auth.uid()) and active and role in ('admin','sales');
if actor is null then raise exception 'No autorizado'; end if;
phone:=regexp_replace(coalesce(p->>'phone',''),'[ ()-]','','g'); nm:=nullif(btrim(p->>'name'),''); company:=nullif(btrim(p->>'company'),''); equip:=nullif(btrim(p->>'equipment'),''); k:=(p->>'request_key')::uuid; src:=p->>'source'; test:=coalesce((p->>'is_test')::boolean,false); owner:=nullif(p->>'assigned_to','')::uuid;
if k is null or phone !~ '^[+][1-9][0-9]{7,14}$' or (nm is null and company is null) or src is null or src not in ('whatsapp_direct','instagram','organic','manual','unknown') or (test and actor_role<>'admin') or length(coalesce(nm,''))>150 or length(coalesce(company,''))>150 or length(coalesce(equip,''))>150 or length(coalesce(p->>'job',''))>2000 or length(coalesce(p->>'locality',''))>150 or length(coalesce(p->>'start_window',''))>150 or length(coalesce(p->>'duration',''))>150 then raise exception 'Datos inválidos'; end if;
perform pg_advisory_xact_lock(hashtextextended(k::text,1));
select id into lid from public.leads where request_key=k and created_by=actor;
if found then return lid; end if;
insert into public.contacts(name,company,phone) values(nm,company,phone) on conflict on constraint contacts_phone_key do nothing;
select c.id into cid from public.contacts c where c.phone=rv_manual_lead.phone;
insert into public.leads(contact_id,assigned_to,source,equipment,job,locality,start_window,duration,request_key,is_test,created_by) values(cid,owner,src,case when equip is null then array[]::text[] else array[equip] end,nullif(btrim(p->>'job'),''),nullif(btrim(p->>'locality'),''),nullif(btrim(p->>'start_window'),''),nullif(btrim(p->>'duration'),''),k,test,actor) returning id into lid;
return lid; end; $function$
