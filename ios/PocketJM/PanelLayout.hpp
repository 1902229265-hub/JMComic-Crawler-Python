#pragma once
// Pocket JM desktop freeze 3dcc0243 (layout), b4656eea (geometry),
// 19cb17dd (display). All decisions are in the original 300 x 425 space.
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <numeric>
#include <tuple>
#include <utility>
#include <vector>

namespace pjpanels {
using std::vector;
using IDs = vector<int>;
struct Box {
    double l,t,r,b;
    double lo(int d) const { return d ? t : l; }
    double hi(int d) const { return d ? b : r; }
    double length(int d) const { return hi(d)-lo(d); }
    double center(int d) const { return (lo(d)+hi(d))/2; }
    double area() const { return std::max(0.,r-l)*std::max(0.,b-t); }
    double anchor(const Box &p,int d) const { return (center(d)-p.lo(d))/std::max(1.,p.length(d)); }
};
using Boxes=vector<Box>;
inline Box unite(Box a,Box b) {
    return {std::min(a.l,b.l),std::min(a.t,b.t),std::max(a.r,b.r),std::max(a.b,b.b)};
}
inline double common(Box a,Box b) {
    return Box{std::max(a.l,b.l),std::max(a.t,b.t),std::min(a.r,b.r),std::min(a.b,b.b)}.area();
}
inline double frac(Box a,Box b) { return common(a,b)/std::max(1.e-7,a.area()); }
inline double iou(Box a,Box b) {
    double s=common(a,b);
    return s/std::max(1.e-7,a.area()+b.area()-s);
}
inline double delta(Box a,Box b) {
    double d=0;
    for(int ax=0;ax<2;ax++) d=std::max(d,std::abs(a.center(ax)-b.center(ax))/
                                    std::max({1.,a.length(ax),b.length(ax)}));
    return d;
}
inline int sides(Box a,Box b) {
    int n=0;
    for(int d=0;d<2;d++) {
        double tolerance=std::max(3.,.06*std::min(a.length(d),b.length(d)));
        n+=std::abs(a.lo(d)-b.lo(d))<=tolerance;
        n+=std::abs(a.hi(d)-b.hi(d))<=tolerance;
    }
    return n;
}
inline int px(double n) { return int(std::nearbyint(n*3)); }
constexpr int W=900,H=1275;
using Gray=vector<uint8_t>;
inline int edges(Box q,const Gray &im) {
    int result=0;
    for(int d=0;d<2;d++) for(int edge:{px(q.lo(d)),px(q.hi(d))}) {
        int a=px(q.lo(1-d)),b=px(q.hi(1-d));
        for(int i=std::max(0,edge-8);i<std::min(d ? H:W,edge+8);i++){
            int hits=0;
            for(int j=a;j<b;j++) hits+=im[d ? i*W+j : j*W+i]<120;
            if(hits>.68*(b-a)){++result;break;}
        }
    }
    return result;
}
struct Detection { Box box; double confidence; };
using Frames=vector<Detection>;
inline bool emptyCore(Box q,const Gray &im) {
    double pad=std::min({5.,.07*q.length(0),.07*q.length(1)});
    int l=px(q.l+pad),r=px(q.r-pad),t=px(q.t+pad),b=px(q.b-pad),dark=0;
    if(r<=l||b<=t) return true;
    for(int y=t;y<b;y++) for(int x=l;x<r;x++) dark+=im[y*W+x]<190;
    return dark<.005*(r-l)*(b-t);
}
inline bool crossingTriple(const IDs &kids,const Frames &raw,Box parent) {
    for(size_t a=0;a<kids.size();a++) for(size_t b=a+1;b<kids.size();b++) {
        Box x=raw[kids[a]].box,y=raw[kids[b]].box;
        if(iou(x,y)>=.10) continue;
        for(size_t c=b+1;c<kids.size();c++){
            Box z=raw[kids[c]].box;
            if(iou(x,z)>=.10||iou(y,z)>=.10) continue;
            if(parent.l-std::max({x.l,y.l,z.l})>3 || parent.t-std::max({x.t,y.t,z.t})>3 ||
               std::min({x.r,y.r,z.r})-parent.r>3 || std::min({x.b,y.b,z.b})-parent.b>3) return true;
        }
    }
    return false;
}
inline Frames prepare(const Frames &raw,const Boxes &text,const Gray &im) {
    int n=int(raw.size());
    vector<bool> drop(n);
    using Pair=std::tuple<double,int,int>;
    vector<Pair> pairs;
    for(int i=0;i<n;i++){
        Box q=raw[i].box;
        drop[i]=emptyCore(q,im)&&std::none_of(text.begin(),text.end(),[&](Box t){return frac(t,q)>.5;});
        for(int j=i+1;j<n;j++) {
            double ov=iou(q,raw[j].box);
            if(ov>=.69) pairs.emplace_back(-ov,i,j);
        }
    }
    std::sort(pairs.begin(),pairs.end());
    for(auto pair:pairs) {
        int i=std::get<1>(pair),j=std::get<2>(pair);
        if(drop[i]||drop[j]) continue;
        if(raw[i].box.area()>raw[j].box.area()) std::swap(i,j);
        Box x=raw[i].box,y=raw[j].box;
        int same=sides(x,y);
        double near=delta(x,y);
        if((-std::get<0>(pair)>=.82 && near<.11)||
           (same>=2&&near<.16&&frac(x,y)>.91&&(edges(x,im)<3||same>=3))){
            bool extra=std::any_of(text.begin(),text.end(),[&](Box t){return frac(t,y)>.96&&frac(t,x)<.35;});
            drop[(extra||raw[j].confidence+.10>=raw[i].confidence) ? i:j]=true;
        }
    }
    IDs ids;
    for(int i=0;i<n;i++) if(!drop[i]) ids.push_back(i);
    for(int i:ids) {
        Box x=raw[i].box;
        IDs kids;
        double occ=0,best=0;
        bool separate=false;
        for(int j:ids) {
            Box y=raw[j].box;
            if(i==j||frac(y,x)<=.73||y.area()>=.74*x.area()) continue;
            for(int k:kids) if(iou(raw[k].box,y)<.1) separate=true;
            kids.push_back(j); occ+=frac(x,y);
            best=std::max(best,raw[j].confidence);
        }
        if(!separate) continue;
        double score=raw[i].confidence;
        if(crossingTriple(kids,raw,x)||(occ>.68&&(score<.90||best>score))||
           (score<.53&&occ>.28)) drop[i]=true;
    }
    Frames kept;
    for(int i:ids) {
        if(drop[i]) continue;
        for(int j:ids){
            if(i==j||drop[j]) continue;
            Box x=raw[i].box,y=raw[j].box;
            if(frac(x,y)>.94&&raw[i].confidence+.16<raw[j].confidence&&x.area()<y.area()*.36&&
               edges(x,im)<3&&raw[i].confidence<.80) {drop[i]=true;break;}
        }
        if(!drop[i]) kept.push_back(raw[i]);
    }
    return kept;
}

// Recursive horizontal gutters first, right column first for vertical cuts.
inline IDs split(const Frames &f,const IDs &ids,bool ltr=false) {
    if(ids.size()<2) return ids;
    using Cost=std::tuple<int,double,double,int>;
    Cost best{3,0,0,0};
    IDs before,after;
    for(int d:{1,0}) {
        IDs z=ids;
        std::stable_sort(z.begin(),z.end(),[&](int a,int b){
            return f[a].box.center(d)<f[b].box.center(d);
        });
        for(size_t pos=1;pos<z.size();pos++) {
            auto cut=z.begin()+pos;
            Box a=f[*std::max_element(z.begin(),cut,[&](int l,int r){
                return f[l].box.hi(d)<f[r].box.hi(d);})].box;
            Box b=f[*std::min_element(cut,z.end(),[&](int l,int r){
                return f[l].box.lo(d)<f[r].box.lo(d);})].box;
            double gap=b.lo(d)-a.hi(d);
            double penalty=std::max(0.,-gap)/std::max(1.,std::min(a.length(d),b.length(d)));
            Cost cost{penalty<=.05 ? 1-d:2,penalty,-gap,1-d};
            if(cost<best) {
                best=cost;
                before.assign(z.begin(),cut); after.assign(cut,z.end());
                if(!d&&!ltr) before.swap(after);
            }
        }
    }
    auto first=split(f,before,ltr),last=split(f,after,ltr);
    first.insert(first.end(),last.begin(),last.end());
    return first;
}
struct Role { IDs parents; bool first=false; };
inline IDs relations(const Frames &f,const Gray &im,bool ltr=false) {
    int n=int(f.size());
    vector<Role> roles(n);
    for(int i=0;i<n;i++){
        Box x=f[i].box;
        IDs candidates,parents;
        int count=0;
        for(int j=0;j<n;j++){
            Box y=f[j].box;
            if(i!=j&&x.area()<.41*y.area()&&frac(x,y)>.18) candidates.push_back(j);
        }
        for(int j:candidates) for(int k:candidates) if(k>j) {
            Box a=f[j].box,b=f[k].box;
            if(iou(a,b)<.08&&frac(x,a)+frac(x,b)>.63&&std::max(frac(x,a),frac(x,b))<.82) {
                parents={j,k}; count++;
            }
        }
        if(count==1 && f[i].confidence>=.65) {
            Box p=unite(f[parents[0]].box,f[parents[1]].box);
            double u=x.anchor(p,0),v=x.anchor(p,1);
            if(v>=.63||v<=.34||u>=.69||u<=.31)
                roles[i]={parents,v<=.34||(v<.63&&u>=.69)};
        }
    }
    for(int l=0;l<n;l++) for(int r=l+1;r<n;r++){
        int i=l,j=r;
        if(f[i].box.area()>f[j].box.area()) std::swap(i,j);
        Box a=f[i].box,b=f[j].box;
        double inside=frac(a,b);
        auto &p=roles[i].parents;
        if(inside<.01||std::find(p.begin(),p.end(),j)!=p.end()) continue;
        double u=a.anchor(b,0),v=a.anchor(b,1);
        if(a.area()/b.area()<=.42&&inside>=.55&&(f[i].confidence>=.65||edges(a,im)>=3)
           &&(u>=.60||u<=.40||v>=.61||v<=.39)&&p.empty()){
            roles[i]={{j},v<.35||(v<=.64&&u>=.5)};
            continue;
        }
        if(!(inside<=.45||(inside<.73&&delta(a,b)>.31&&iou(a,b)<.40&&
                           std::min(f[i].confidence,f[j].confidence)>.54))) return {};
    }
    IDs roots,pending;
    for(int i=0;i<n;i++) (roles[i].parents.empty()?roots:pending).push_back(i);
    IDs seq=split(f,roots,ltr);
    while(!pending.empty()){
        IDs ready,rest;
        for(int i:pending){
            auto &p=roles[i].parents;
            bool ok=std::all_of(p.begin(),p.end(),[&](int j){
                return std::find(seq.begin(),seq.end(),j)!=seq.end();
            });
            (ok?ready:rest).push_back(i);
        }
        if(ready.empty()) return {};
        vector<IDs> slots(seq.size()+1);
        for(int i:split(f,ready,ltr)){
            int low=int(seq.size()),high=-1;
            for(int j:roles[i].parents) {
                int ix=int(std::find(seq.begin(),seq.end(),j)-seq.begin());
                low=std::min(low,ix);high=std::max(high,ix);
            }
            if(high-low>1) return {};
            slots[roles[i].first ? low : high+1].push_back(i);
        }
        IDs next;
        for(size_t k=0;k<=seq.size();k++){
            next.insert(next.end(),slots[k].begin(),slots[k].end());
            if(k<seq.size()) next.push_back(seq[k]);
        }
        seq.swap(next);pending.swap(rest);
    }
    return seq;
}

// Look for heavy strokes through a break in the separating line, in each axis.
inline bool seam(Box a,Box b,const Gray &im) {
    for(int d=0;d<2;d++){
        int t=1-d;
        Box u=a,v=b;
        if(u.lo(d)>v.lo(d)) std::swap(u,v);
        double gap=v.lo(d)-u.hi(d);
        double low=std::max(u.lo(t),v.lo(t)),high=std::min(u.hi(t),v.hi(t));
        if(gap< -8||gap>15||high-low<25) continue;
        int start=px(low),len=px(high)-start,limit=d ? H:W;
        int l=std::min(px(u.hi(d)),px(v.lo(d))),r=std::max(px(u.hi(d)),px(v.lo(d)));
        int left=std::max(0,l-7),right=std::min(limit,r+7);
        auto at=[&](int x,int y){return im[d ? x*W+start+y : (start+y)*W+x];};
        int best=-1,line=0;
        for(int x=left;x<right;x++){
            int below=0;
            for(int y=0;y<len;y++) below+=at(x,y)<110;
            if(below>best) {best=below;line=x;}
        }
        if(best<.49*len) continue;
        IDs border(len,0);
        for(int y=0;y<len;y++) for(int x=std::max(left,line-1);x<std::min(right,line+2);x++)
            if(at(x,y)<125) border[y]=1;
        auto solid=[&](int from,int to){
            return std::accumulate(border.begin()+from,border.begin()+to,0)>.62*(to-from);
        };
        for(int p=0;p<len;){
            if(border[p]) {p++;continue;}
            int begin=p;
            while(p<len&&!border[p]) ++p;
            if(begin<4||p>len-4||p-begin<11||!solid(std::max(0,begin-15),begin)||
               !solid(p,std::min(len,p+15))) continue;
            int x0=std::max(0,l-40),x1=std::min(limit,r+40);
            int y0=std::max(-start,begin-5),y1=std::min((d?W:H)-start,p+5);
            int thick=0;
            for(int y=y0;y<y1;y++) for(int x=x0;x<x1;x++){
                bool dark=true;
                for(int yy=std::max(y0,y-2);dark&&yy<std::min(y1,y+3);yy++)
                    for(int xx=std::max(x0,x-2);xx<std::min(x1,x+3);xx++)
                        if(at(xx,yy)>=100){dark=false;break;}
                if(dark&&++thick>=18) return true;
            }
        }
    }
    return false;
}
inline Box expand(Box q){
    return {q.l<=38 ? 0.:q.l-12, q.t<=38 ? 0.:q.t-12,
            q.r>=262 ? 300.:q.r+12, q.b>=387 ? 425.:q.b+12};
}
inline bool missingInk(const Boxes &views,const Gray &im){
    Gray mask(W*H);
    int total=0;
    for(int i=0;i<W*H;i++) total+=(mask[i]=im[i]<187);
    for(Box q:views) for(int y=px(q.t);y<px(q.b);y++)
        std::fill(mask.begin()+y*W+px(q.l),mask.begin()+y*W+px(q.r),uint8_t(0));
    int lost=std::accumulate(mask.begin(),mask.end(),0);
    if(lost>.02*total) return true;
    if(lost<=.002*total) return false;
    // Same 9 x 9 dilation and 8-connected component test used in views.py.
    Gray islands(W*H,0);
    for(int i=0;i<W*H;i++) if(mask[i]){
        int x=i%W,y=i/W;
        for(int k=std::max(0,y-4);k<=std::min(H-1,y+4);k++)
            std::fill(islands.begin()+k*W+std::max(0,x-4),
                      islands.begin()+k*W+std::min(W,x+5),uint8_t(1));
    }
    IDs stack;
    for(int pos=0;pos<W*H;pos++) if(islands[pos]){
        int l=W,r=0,t=H,b=0,n=0;
        islands[pos]=0;stack.push_back(pos);
        while(!stack.empty()){
            int p=stack.back();stack.pop_back();
            int x=p%W,y=p/W;
            l=std::min(l,x);r=std::max(r,x);t=std::min(t,y);b=std::max(b,y);
            if(++n>1700&&r-l+1>=22&&b-t+1>=22) return true;
            for(int j=std::max(0,y-1);j<=std::min(H-1,y+1);j++)
                for(int i=std::max(0,x-1);i<=std::min(W-1,x+1);i++){
                    int index=j*W+i;
                    if(islands[index]) {islands[index]=0;stack.push_back(index);}
                }
        }
    }
    return false;
}
// mode: 0 automatic, 1 rows, 2 columns. Evidence: 0 excluded, 1 ordinary,
// 2 strong two-column page, 3 incomplete grid (requires a book vote).
inline IDs ordered(const Frames &f,const Gray &im,int mode,bool ltr,int &kind) {
    kind=0;
    auto normal=relations(f,im,ltr);
    if(normal.size()<2) return {};
    if(normal.size()>=3) kind=1;
    IDs left,right,breaks;
    double lo=300,hi=0;
    for(auto &v:f){lo=std::min(lo,v.box.l);hi=std::max(hi,v.box.r);}
    double middle=(lo+hi)/2, width=hi-lo;
    for(int i:normal){
        Box b=f[i].box;
        if(b.l<middle-.17*width && b.r>middle+.17*width) breaks.push_back(i);
        else (b.center(0)<middle?left:right).push_back(i);
    }
    if(left.empty()||right.empty()) return normal;
    auto top=[&](int a,int b){return f[a].box.t<f[b].box.t;};
    for(auto *group:{&left,&right,&breaks}) std::stable_sort(group->begin(),group->end(),top);
    double maxL=0,minR=300,minW=300,maxW=0,minH=425,maxH=0;
    for(auto *group:{&left,&right}){
        double bottom=-425,low=300,high=0;
        for(int i:*group){
            Box b=f[i].box;
            // Interlocking rows and nested inserts stay with the b24 logic.
            if(b.t<bottom-2) return normal;
            bottom=b.b;
            low=std::min(low,b.center(0)); high=std::max(high,b.center(0));
            if(group==&left) maxL=std::max(maxL,b.r);
            else minR=std::min(minR,b.l);
            minW=std::min(minW,b.length(0)); maxW=std::max(maxW,b.length(0));
            minH=std::min(minH,b.length(1)); maxH=std::max(maxH,b.length(1));
        }
        if(mode!=2 && high-low>.07*width) return normal;
    }
    if(minR-maxL< (mode==2 ? 0 : std::max(3.,width*.016))) return normal;
    IDs result;
    size_t l=0,r=0;
    int paired=0;
    double bottom=-425;
    for(size_t s=0;s<=breaks.size();++s){
        double cut=s<breaks.size()?f[breaks[s]].box.t:426;
        if(cut<bottom-2) return normal;
        IDs a,b;
        auto take=[&](const IDs &src,size_t &pos,IDs &dst){
            while(pos<src.size()&&f[src[pos]].box.t<cut){
                Box q=f[src[pos]].box;
                if(q.t<bottom-2||q.b>cut+2) return false;
                dst.push_back(src[pos++]);
            }
            return true;
        };
        if(!take(left,l,a)||!take(right,r,b)) return normal;
        for(int i:a) for(int j:b)
            if(std::abs(f[i].box.center(1)-f[j].box.center(1))<=.27*minH) ++paired;
        if(!ltr) a.swap(b);
        result.insert(result.end(),a.begin(),a.end());
        result.insert(result.end(),b.begin(),b.end());
        if(s<breaks.size()){
            result.push_back(breaks[s]);
            bottom=f[breaks[s]].box.b;
        }
    }
    auto small=std::min(left.size(),right.size()),large=std::max(left.size(),right.size());
    if(small>=3 && minW>=.82*maxW && minH>=.74*maxH && paired>=3 &&
       size_t(paired+1)>=large) kind=2;
    else if(small>=2 && large>=3 && large<=small+1 && minW>=.73*maxW &&
            minH>=.60*maxH && paired>=2) kind=3;
    return mode==2||(mode==0&&kind>=2)?result:normal;
}


// A standalone text detection spanning the central gutter can be a title
// without a frame. Only add it in a clear horizontal gap on a grid.
inline void addHeadings(Frames &f,const Boxes &text) {
    for(auto q:text){
        if(q.l>100||q.r<200||q.length(0)<2*q.length(1)) continue;
        if(std::any_of(f.begin(),f.end(),[&](const auto &a){
            return a.box.t<q.b && a.box.b>q.t;
        })) continue;
        f.push_back({q,1.});
    }
}

// Empty is the sole whole-page result. Never promote an ambiguous crop.
inline Boxes windows(const Frames &raw,const Boxes &text,const Gray &im,
                     int mode=0,bool ltr=false,int *evidence=nullptr){
    if(im.size()!=W*H||raw.size()<2) return {};
    Frames f=prepare(raw,text,im);
    int kind=0;
    auto seq=ordered(f,im,mode,ltr,kind);
    if(kind>=2 || mode==2){
        auto old=f.size();
        addHeadings(f,text);
        if(f.size()!=old) seq=ordered(f,im,mode,ltr,kind);
    }
    if(evidence) *evidence=kind;
    int n=int(seq.size());
    if(n<2) return {};
    Boxes b,e,views;
    for(int i:seq) {b.push_back(f[i].box);e.push_back(expand(f[i].box));}
    vector<bool> join(n,false);
    for(int i=0;i<n;i++) for(int j=i+1;j<n;j++) if(seam(b[i],b[j],im)) {
        if(j!=i+1) return {};
        join[i]=true;
    }
    for(Box q:text){
        if(std::any_of(e.begin(),e.end(),[&](Box box){return frac(q,box)>=.999;})) continue;
        int found=-1;
        for(int i=0;i+1<n;i++) if(std::min(frac(q,e[i]),frac(q,e[i+1]))>.03
                                  &&frac(q,unite(e[i],e[i+1]))>=.999) {
            if(found!=-1) return {};
            found=i;
        }
        if(found<0) return {};
        join[found]=true;
    }
    for(int i=0;i<n;i++){
        Box q=e[i];
        if(join[i]){
            if(i+1>=n||join[i+1]) return {};
            q=unite(q,e[++i]);
            for(int k=i+1;k<n;k++) if(frac(b[k],q)>.45) return {};
        }
        if(q.area()>=.90*300*425) return {};
        views.push_back(q);
    }
    if(views.size()<2||missingInk(views,im)) return {};
    return views;
}
} // namespace pjpanels
