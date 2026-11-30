import { NextResponse } from "next/server";

export const runtime = "nodejs";
const fail=(status:number)=>NextResponse.json({error:"No se pudo confirmar la solicitud."},{status});
const fields=["name","phone","equipment","job","locality","start_window","duration","privacy","request_key"] as const;
const attrKeys=["utm_source","utm_medium","utm_campaign","utm_content","utm_term","campaign_id","adset_id","ad_id","fbclid"];
export async function POST(req:Request){
 const url=process.env.SUPABASE_URL;
 const key=process.env.SUPABASE_SERVICE_ROLE_KEY;
 if(!url||!key)return fail(503);
 const origin=req.headers.get("origin");
 const host=req.headers.get("host");
 if(!origin||!host||origin!=="https://"+host)return fail(403);
 if(!req.headers.get("content-type")?.startsWith("application/json"))return fail(415);
 try{
 const reader=req.body?.getReader();
 if(!reader)return fail(400);
 const decoder=new TextDecoder();let raw="",size=0;
 while(true){const {done,value}=await reader.read();if(done)break;size+=value.byteLength;if(size>16000){await reader.cancel();return fail(413);}raw+=decoder.decode(value,{stream:true});}
 raw+=decoder.decode();
 const b=JSON.parse(raw);
 if(!b||typeof b!=="object"||Array.isArray(b)||b.website)return fail(400);
 const p:Record<string,unknown>={};
 for(const f of fields){if(typeof b[f]!=="string")return fail(400);p[f]=b[f].trim();}
 const phone=String(p.phone).replace(/[\s().-]/g,"");
 if(!/^\+[1-9][0-9]{7,14}$/.test(phone)||!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(p.request_key)))return fail(400);
 p.phone=phone;
 p.attribution=Object.fromEntries(attrKeys.filter(k=>typeof b.attribution?.[k]==="string").map(k=>[k,b.attribution[k].slice(0,500)]));
 p.landing_path=typeof b.landing_path==="string"?b.landing_path.slice(0,300):"/";
 const res=await fetch(url.replace(/\/$/,"")+"/rest/v1/rpc/rv_submit_quote",{method:"POST",headers:{apikey:key,Authorization:"Bearer "+key,"Content-Type":"application/json"},body:JSON.stringify({p}),cache:"no-store",signal:AbortSignal.timeout(10000)});
 if(!res.ok){const e=await res.json().catch(()=>null);return fail(e?.code==="22023"?400:e?.code==="P0001"?429:502);}
 const result=await res.json();
 if(typeof result?.id!=="string"||typeof result?.created!=="boolean")return fail(502);
 return NextResponse.json({id:result.id,created:result.created});
 }catch{return fail(400);}
}
