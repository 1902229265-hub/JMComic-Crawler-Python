// g++ -std=c++17 ios/tests/PanelOrderTests.cpp -o /tmp/order && /tmp/order
#include "../PocketJM/PanelLayout.hpp"
#include <cassert>
#include <iostream>
using namespace pjpanels;
int main(){
    Gray paper(W*H,255);
    Frames grid;
    for(int y:{10,110,210,310})
        for(int x:{12,156}) grid.push_back({Box{double(x),double(y),x+132.,y+91.},.97});
    IDs rtl{1,3,5,7,0,2,4,6}, rows{1,0,3,2,5,4,7,6};
    assert(relations(grid,paper)==rows);
    int kind=0;
    assert(ordered(grid,paper,0,false,kind)==rtl && kind==2);
    assert(ordered(grid,paper,0,true,kind)==IDs({0,2,4,6,1,3,5,7}));
    assert(ordered(grid,paper,1,false,kind)==rows);
    Boxes words;
    for(auto a:grid) words.push_back({a.box.l+5,a.box.t+5,a.box.l+21,a.box.t+24});
    auto shown=windows(grid,words,paper,0,false,&kind);
    assert(shown.size()==8 && kind==2);
    for(int i=0;i<8;i++) assert(iou(shown[i],expand(grid[rtl[i]].box))>.999);
    words.push_back({10,202,290,209});
    shown=windows(grid,words,paper);
    assert(shown.size()==9 && shown[4].length(0)>280);
    Frames thirds(grid.begin(),grid.begin()+6);
    assert(ordered(thirds,paper,0,false,kind)==IDs({1,3,5,0,2,4}) && kind==2);
    addHeadings(grid,{{10,202,290,209},{20,20,260,70}});
    assert(grid.size()==9);
    assert(ordered(grid,paper,0,false,kind)==IDs({1,3,0,2,8,5,7,4,6}));
    grid[8].box={4,202,292,209};
    assert(ordered(grid,paper,0,true,kind)==IDs({0,2,1,3,8,4,6,5,7}));
    Frames weak(thirds.begin(),thirds.end()-1);
    assert(ordered(weak,paper,0,false,kind)==IDs({1,3,0,2,4}) && kind==3);
    Frames ordinary{{{0,0,300,140},.99},{{0,150,90,245},.99},{{100,150,300,245},.99},{{0,250,300,423},.99}};
    assert(ordered(ordinary,paper,0,false,kind)==IDs({0,2,1,3}) && kind==1);
    assert(ordered(ordinary,paper,0,true,kind)==IDs({0,1,2,3}));
    thirds[0].box.r=155;
    assert(ordered(thirds,paper,0,false,kind)==relations(thirds,paper) && kind!=2);
    std::cout<<"panel order OK\n";
}
