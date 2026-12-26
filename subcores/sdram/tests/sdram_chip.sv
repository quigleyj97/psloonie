// This is a Verlog clone of an SDRAM chip to help with testing the controller.
module sdram_chip #(parameter TAP=0)(
    input clk, reset, initialized, corrupt,
    input [2:0] pins, input [12:0] a, input [1:0] ba, dqm, input oe,
    input [15:0] dq_in, output reg [15:0] dq
);
    reg [15:0] cells[0:2097151];
    reg [9:0] row[0:3];
    reg [3:0] opened=0;
    reg [20:0] read_addr,write_addr,addr;
    reg [5:0] issue=0;
    reg [20:0] pipe[0:5];
    reg [1:0] masked[0:5];
    integer writes=0,reads=0,refreshes=0,cycle=0,last_refresh=0,last_column=-100,last_activate=-100;
    integer act_at[0:3],closed_at[0:3],write_end[0:3],read_at[0:3];
    initial for (integer k=0;k<4;k=k+1) begin
        act_at[k]=-100; closed_at[k]=-100; write_end[k]=-100; read_at[k]=-100;
    end
    always @(posedge clk) begin
        cycle=cycle+1;
        if(initialized && cycle-last_refresh>810) $fatal(1,"Refresh deadline");
        if (issue[1+TAP]) begin
            if(reads!=0) $fatal(1,"Interrupted read");
            read_addr=pipe[1+TAP];
            reads=8;
        end
        if (reads>0) begin
            if(oe) $fatal(1,"Data bus contention");
            dq<=cells[read_addr] ^ corrupt;
            // A mask acts on the beat two clocks later.
            if (masked[TAP]!=0) dq<=16'hxxxx;
            read_addr[2:0]=read_addr[2:0]+1; reads=reads-1;
        end else dq<=16'hxxxx;
        for(integer k=5;k>0;k=k-1) begin pipe[k]=pipe[k-1]; masked[k]=masked[k-1]; end
        masked[0]=dqm;
        issue={issue[4:0],1'b0};
        if(!reset) case(pins)
            0: if (a!==13'h033 || refreshes<8) $fatal(1,"SDRAM mode");
            1: begin
                if(opened || cycle-last_refresh<7) $fatal(1,"Illegal refresh");
                for(integer k=0;k<4;k=k+1) if(cycle-closed_at[k]<3) $fatal(1,"Refresh too soon after precharge");
                refreshes=refreshes+1; last_refresh=cycle;
            end
            2: for(integer k=0;k<4;k=k+1) if(a[10] || k==ba) begin
                if(opened[k] && cycle-act_at[k]<5) $fatal(1,"tRAS");
                if(cycle-write_end[k]<2 || (writes>0 && write_addr[20:19]==k)) $fatal(1,"Write recovery");
                if(cycle-read_at[k]<6) $fatal(1,"Read cut short by a precharge");
                opened[k]=0; closed_at[k]=cycle;
            end
            3: begin
                if(opened[ba] || cycle-closed_at[ba]<3 || cycle-last_refresh<7) $fatal(1,"Activate");
                if(cycle-act_at[ba]<7) $fatal(1,"tRC");
                if(cycle-last_activate<2) $fatal(1,"tRRD");
                opened[ba]=1; row[ba]=a[9:0]; act_at[ba]=cycle; last_activate=cycle;
            end
            4,5: begin
                if(!opened[ba] || a[10] || a[0] || (pins==4 && a[2:0]!=0) || cycle-act_at[ba]<3) $fatal(1,"Column");
                if(cycle-last_column<8 || writes!=0) $fatal(1,"Burst cut short");
                last_column=cycle;
                addr={ba,row[ba],a[8:0]};
                if(pins==4) begin write_addr=addr; writes=8; end
                else begin issue[0]=1; pipe[0]=addr; read_at[ba]=cycle; end
            end
            7: ;
            default: $fatal(1,"Unknown command %b",pins);
        endcase
        if(writes>0) begin
            if(!oe) $fatal(1,"Missing data");
            if(!dqm[0]) cells[write_addr][7:0]=dq_in[7:0];
            if(!dqm[1]) cells[write_addr][15:8]=dq_in[15:8];
            write_end[write_addr[20:19]]=cycle;
            write_addr[2:0]=write_addr[2:0]+1; writes=writes-1;
        end
    end
endmodule
