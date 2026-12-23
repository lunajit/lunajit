local ffi=require"ffi" ffi.cdef[[void qsort(void*,size_t,size_t,int(*)(const int*,const int*));]]
local t,n={},0
while true do local k=n local ok,c=pcall(ffi.cast,"int(*)(int,double,int,int,int,int,int,int,double)",function(a,b,c,d,e,f,g,h,i) if a==-1 then error("e"..k,0) end return a*k+b+g+h*i end) if not ok then print(n>=32,c) break end n=n+1 t[n]=c end
local bad=0 for k=0,n-1 do if t[k+1](3,2.0,1,1,1,1,7,11,0.5)~=math.floor(3*k+2+7+5.5) then bad=bad+1 end local ok,e=pcall(t[k+1],-1,0,0,0,0,0,0,0,0) if ok or e~="e"..k then bad=bad+1 end end print("bad",bad)
for i=1,n,2 do t[i]:free() end local a=ffi.new("int[9]",{5,3,9,1,8,2,7,4,6}) ffi.C.qsort(a,9,4,function(x,y) return x[0]-y[0] end) for i=0,8 do io.write(a[i]," ") end print()
