layout(binding=0) uniform sampler2D tBase; layout(binding=1) uniform sampler2D tNorm; layout(binding=2) uniform sampler2D tMask;
layout(location=0) in vec4 vTan; layout(location=1) in vec4 vNrm; layout(location=2) in vec4 vUV;
layout(location=0) out vec4 o0; layout(location=1) out vec4 o1; layout(location=2) out vec4 o2; layout(location=3) out vec4 o3;
void main(){ vec4 b=texture(tBase,vUV.xy); float d=fract(dot(vec3(gl_FragCoord.xy+View[118].xy,1.0),vec3(0.0671,0.00583,1.0))); if(b.a*texture(tMask,vUV.zw).r+(d-0.5)*Mat[1].x-0.3333<0.0) discard; vec3 nt=texture(tNorm,vUV.xy).xyz*2.0-1.0; vec3 n=normalize(nt.x*vTan.xyz+nt.y*cross(vNrm.xyz,vTan.xyz)+nt.z*vNrm.xyz); if(!gl_FrontFacing) n=-n;
 o0=vec4(b.rgb*Mat[2].rgb*View[127].x*View[135].x,0.0); o1=vec4(n*0.5+0.5,1.0); o2=vec4(0.0,0.5,Mat[1].y,6.0/255.0); o3=vec4(sqrt(clamp(b.rgb,vec3(0.0),vec3(1.0))),Mat[1].z);}
