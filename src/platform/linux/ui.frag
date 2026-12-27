#version 330 core
in vec2 p;
flat in vec4 bounds, clip, color, params, aux;
uniform vec2 viewport, pointer;
uniform sampler2D atlas, backdrop;
uniform float scale;
out vec4 outColor;
float edge(float d) {return clamp(.5-d*scale,0.,1.);}
float hash(float x){return fract(sin(x*171.3)*1642.7);}
vec3 landscape(vec2 uv, float variant) {
    // A stepped horizon, pixel clouds and three layers of pine-covered foothills.
    float n=variant<2.?32.:48.;
    vec2 g=floor(uv*vec2(n*bounds.z/bounds.w,n));
    float x=g.x+variant*13., y=g.y/n;
    vec3 sky=mix(color.rgb,vec3(1.,.93,.77),y*.94);
    float cloud=hash(floor((x+floor(g.y/2.)*5.)/6.)+floor(g.y/2.)*35.);
    if(cloud>.85 && y<.45)sky=mix(sky,vec3(1.),.55);
    if(length(g-vec2(floor(.72*n*bounds.z/bounds.w),n*.28))<n*.105) sky=vec3(1.,.98,.77);
    for(int i=0;i<3;i++){
        float f=float(i);
        float ridge=.48+.14*f+.11*sin(.14*x+f*2.6)+.06*cos(.23*x+f)+.045*hash(floor(x/2.));
        vec3 base=mix(color.rgb*.76,vec3(.04,.15,.21),.20+f*.30);
        if(y>ridge) sky=mix(base,vec3(.85,.96,1.),.31-f*.14);
        float trunk=mod(g.x,8.)-4.;
        float ground=.72+.13*f+.07*sin(.14*(x-trunk)+f);
        float height=ground-y;
        if(i>0 && height>0. && abs(trunk)<=floor((.27-height)*12.) && hash(floor(g.x/8.)+f)>.38) sky=base;
    }
    return sky;
}
vec3 blur(float radius) {
    vec2 coord=vec2(p.x/viewport.x,1.-p.y/viewport.y);
    vec3 sum=vec3(0.);
    for(int y=-2;y<=2;y++) for(int x=-2;x<=2;x++)
        sum+=texture(backdrop,coord+vec2(x,y)*radius*.35/viewport).rgb;
    return sum/25.;
}
void main(){
    vec2 uv=(p-bounds.xy)/bounds.zw;
    int kind=int(params.x);
    vec3 rgb=color.rgb;
    float alpha=color.a;
    if(kind==4 || kind==8){
        if(any(lessThan(uv,vec2(0)))||any(greaterThanEqual(uv,vec2(1))))discard;
        float a=texture(atlas,aux.xy+uv*aux.zw).r;
        if(kind==4) alpha*=a;
        else {
            rgb=mix(mix(vec3(.047,.23,.65),vec3(.01,.26,.74),step(1.18,uv.x+uv.y)),vec3(.99,.63,.08),smoothstep(.0,.5,a));
            rgb=mix(rgb,vec3(1.),smoothstep(.5,1.,a));
            vec2 q=abs(uv-.5)-.30;
            alpha*=edge((length(max(q,vec2(0)))+min(max(q.x,q.y),0.)-.2)*bounds.z);
        }
    } else if(kind==5){
        vec2 v=aux.zw-aux.xy;
        float t=clamp(dot(p-aux.xy,v)/max(.0001,dot(v,v)),0.,1.);
        alpha*=edge(length(p-aux.xy-t*v)-params.y);
    } else if(kind==7){
        vec3 bg=blur(2.);
        float veil=clamp(length((p-aux.xy)/viewport)*.65,.08,.5);
        rgb=mix(mix(vec3(dot(bg,vec3(.21,.72,.07))),bg,.88),rgb,veil);
    } else {
        float r=min(params.y,min(bounds.z,bounds.w)*.5);
        vec2 q=abs(p-bounds.xy-bounds.zw*.5)-bounds.zw*.5+r;
        float d=length(max(q,0.))+min(max(q.x,q.y),0.)-r;
        float mask=edge(d);
        float rim=mask-edge(d+1.);
        if(kind==6)rgb=landscape(uv,params.z);
        if(kind==3 && params.z>0.){
            vec3 bg=blur(27.);
            bg=mix(vec3(dot(bg,vec3(.21,.72,.07))),bg,2.15);
            rgb=mix(clamp(((bg-.5)*1.28+.5)*.96,0.,1.),rgb,.88);
        }
        if(kind==1 || kind==3){
            float light=exp(-length(pointer-p)/54.);
            rgb+=.032*(1.-2.*uv.y)+light*.085;
            rgb+=rim*(.34*light+.23*(.48-uv.y));
            float shadow=exp(-max(0.,d)*.42)*(.105+.06*uv.y);
            if(d>0.) {rgb*=mask; alpha=max(alpha*mask,shadow);}
            else alpha*=mask;
        } else {
            if(kind==2)rgb-=rim*.10+.043*exp(-max(0.,-d)*.64)*(1.-uv.y);
            if(kind==9)mask=rim;
            alpha*=mask;
        }
    }
    outColor=vec4(rgb*alpha,alpha);
}
