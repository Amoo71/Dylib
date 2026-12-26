layout(std140, binding=0) uniform ViewCB { vec4 View[160]; };
layout(std140, binding=1) uniform PrimCB { vec4 Prim[32]; };
layout(std140, binding=2) uniform MatCB { vec4 Mat[32]; };
vec3 octToDir(vec2 o){ vec3 n=vec3(o,1.0-abs(o.x)-abs(o.y)); if(n.z<0.0) n.xy=(1.0-abs(n.yx))*vec2(n.x>=0.0?1.0:-1.0,n.y>=0.0?1.0:-1.0); return normalize(n);}
float D_GGX(float a2,float NoH){ float d=(NoH*a2-NoH)*NoH+1.0; return a2/(3.14159265*d*d);}
float Vis(float a2,float NoV,float NoL){ float a=sqrt(a2); float v=NoL*(NoV*(1.0-a)+a); float l=NoV*(NoL*(1.0-a)+a); return 0.5/(v+l+1e-5);}
vec3 F_S(vec3 s,float VoH){ float f=pow(1.0-VoH,5.0); return clamp(50.0*s.g,0.0,1.0)*f+(1.0-f)*s;}
vec2 EnvBRDFApprox(float r,float NoV){ vec4 c0=vec4(-1,-0.0275,-0.572,0.022),c1=vec4(1,0.0425,1.04,-0.04); vec4 q=r*c0+c1; float a=min(q.x*q.x,exp2(-9.28*NoV))*q.x+q.y; return vec2(-1.04,1.04)*a+q.zw;}
