"use client";
import { useRef, useState } from "react";
import type { FormEvent } from "react";
const equipment = ["Manipulador telescópico","Retroexcavadora","Minicargadora","Brazo articulado","Plataforma tijera","Autoelevador","Excavadora","Varios equipos","Necesito asesoramiento"];
const dates = ["Lo antes posible","Dentro de 7 días","Entre 8 y 30 días","Dentro de 1 a 3 meses","A definir"];
const durations = ["Menos de una semana","Una semana","Una quincena","Un mes","Más de un mes","A definir"];
export default function QuoteForm() {
 const [state,setState]=useState<"idle"|"sending"|"error"|"success">("idle");
 const [link,setLink]=useState("");
 const requestKey=useRef("");
 const busy=useRef(false);
 async function submit(e:FormEvent<HTMLFormElement>){
 e.preventDefault(); if(busy.current||state==="success")return;
 busy.current=true;setState("sending");
 const f=new FormData(e.currentTarget);
 const params=new URLSearchParams(window.location.search);
 const attribution=Object.fromEntries(["utm_source","utm_medium","utm_campaign","utm_content","utm_term","campaign_id","adset_id","ad_id","fbclid"].flatMap(k=>params.has(k)?[[k,params.get(k)]]:[]));
 try{
 if(!requestKey.current)requestKey.current=crypto.randomUUID();
 const res=await fetch("/api/quote",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({...Object.fromEntries(f),request_key:requestKey.current,attribution,landing_path:location.pathname})});
 if(!res.ok)throw new Error("submit failed");
 const result=await res.json();
 if(result.created){try{(window as typeof window & {fbq?:(...args:unknown[])=>void}).fbq?.("track","Lead",{}, {eventID:requestKey.current});}catch{}}
 setLink("https://wa.me/541178561028?text="+encodeURIComponent("Hola Rental Vial, envié una solicitud de cotización desde la web. Referencia: "+result.id));
 setState("success");
 }catch{setState("error");}finally{busy.current=false;}
 }
 return <section id="cotizacion" className="rv-quote section-pad"><div className="section-heading"><span className="eyebrow">COTIZACIÓN PERSONALIZADA</span><h2>Cotizá tu próximo alquiler.</h2><p>Contanos qué necesitás para tu obra. Equipos sin operador ni combustible; traslado cotizado por separado.</p></div>
 {state==="success"?<div role="status" className="rv-quote-form"><h3>¡Recibimos tu solicitud!</h3><p>Podés continuar la consulta con nuestro equipo por WhatsApp.</p><a className="button button-primary" href={link}>Continuar por WhatsApp</a></div>:<form className="rv-quote-form" onSubmit={submit}>
 <label>Nombre o empresa<input name="name" autoComplete="name" required maxLength={120}/></label>
 <label>WhatsApp (con código de país)<input name="phone" type="tel" autoComplete="tel" placeholder="+54 9 11 1234 5678" required maxLength={30}/></label>
 <label>Maquinaria<select name="equipment" required defaultValue=""><option value="" disabled>Seleccioná un equipo</option>{equipment.map(v=><option key={v}>{v}</option>)}</select></label>
 <label>Localidad de la obra<input name="locality" required maxLength={150}/></label>
 <label>¿Cuándo la necesitás?<select name="start_window" required defaultValue=""><option value="" disabled>Seleccioná una opción</option>{dates.map(v=><option key={v}>{v}</option>)}</select></label>
 <label>Duración estimada<select name="duration" required defaultValue=""><option value="" disabled>Seleccioná una opción</option>{durations.map(v=><option key={v}>{v}</option>)}</select></label>
 <label className="rv-full">Trabajo a realizar<textarea name="job" required maxLength={1000} rows={3}/></label>
 <label className="rv-full rv-consent"><input type="checkbox" name="privacy" value="yes" required/> Leí el <a href="/privacidad" target="_blank" rel="noreferrer">aviso de privacidad</a> y solicito que Rental Vial me contacte por esta cotización.</label>
 <div className="rv-trap" aria-hidden="true"><label>No completar<input name="website" tabIndex={-1} autoComplete="off"/></label></div>
 <button className="button button-primary rv-full" disabled={state==="sending"}>{state==="sending"?"Enviando…":"Solicitar cotización"}</button>
 {state==="error"&&<p className="rv-full" role="alert">No pudimos confirmar el envío. Intentá nuevamente o consultanos por WhatsApp.</p>}
 </form>}</section>;
}
