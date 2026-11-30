import { NextResponse } from "next/server";
export async function POST(){return NextResponse.json({error:"Formulario en preparación. La recepción de solicitudes aún no está habilitada."},{status:503});}
