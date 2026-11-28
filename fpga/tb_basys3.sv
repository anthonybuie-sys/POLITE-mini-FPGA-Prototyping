`timescale 1ns/1ps
`default_nettype none
module tb_basys3;
    reg clk = 0;
    always #5 clk = ~clk;
    reg btnU = 0, btnC = 0, btnL = 0;
    reg [15:0] sw = 0;
    wire [15:0] led;
    basys3_top #(.DEBOUNCE_CYCLES(4)) dut (.*);

    integer observed_cases = 0;
    integer custom_runs = 0;
    integer i, j, k;
    reg [7:0] r, c;
    reg [95:0] want;
    reg [95:0] base_result;

    // Independent arithmetic oracle: signed nibble -> signed integer,
    // then truncate the product to the ASIC's 24-bit accumulator width.
    function automatic integer s4(input [3:0] v);
        s4 = int'(v);
        if (v[3]) s4 = s4 - 16;
    endfunction
    function automatic [95:0] outer(input [7:0] a, b);
        reg [23:0] p0, p1, p2, p3;
        begin
            p0 = s4(a[7:4]) * s4(b[7:4]);
            p1 = s4(a[7:4]) * s4(b[3:0]);
            p2 = s4(a[3:0]) * s4(b[7:4]);
            p3 = s4(a[3:0]) * s4(b[3:0]);
            outer = {p3,p2,p1,p0};
        end
    endfunction
    function automatic [95:0] expected_case(input [2:0] id);
        case (id)
            0: expected_case = outer(8'h12,8'h34);
            1: expected_case = {24'd16,24'd12,24'd8,24'd6};
            2: expected_case = outer(8'hE3,8'h4D);
            3: expected_case = 0;
            4: expected_case = outer(8'h87,8'h87);
            5: expected_case = {24'hFFFFFF,24'd18,24'd10,24'hFFFFFB};
            default: expected_case = 96'hx;
        endcase
    endfunction

    // Check each completed case before the harness can clear its result.
    always @(negedge clk) begin
        if (!dut.reset && dut.state == 4'd5) begin
            if (!dut.custom_mode) begin
                if (dut.result !== expected_case(dut.case_id))
                    $fatal(1,"Case %0d: result=%024h expected=%024h",dut.case_id,dut.result,expected_case(dut.case_id));
                observed_cases = observed_cases + 1;
            end else custom_runs = custom_runs + 1;
        end
    end

    task automatic cycles(input integer n);
        repeat(n) @(negedge clk);
    endtask
    task automatic wait_idle;
        integer t;
        begin
            t=0;
            while (led[12] !== 1'b0 && t<1000) begin cycles(1); t=t+1; end
            if (t==1000 || led[14] !== 1'b0 || led[13] !== 1'b1)
                $fatal(1,"Timeout or error: LED=%h state=%0d",led,dut.state);
        end
    endtask
    task automatic custom(input [7:0] a,b);
        begin
            sw={a,b};
            cycles(4);
            // Short mechanical bounce: does not meet debounce threshold.
            btnC=1; cycles(1); btnC=0; cycles(1);
            btnC=1; cycles(12);
            if (led[12] !== 1'b1) $fatal(1,"Custom press did not launch");
            wait_idle();
            if (dut.result !== outer(a,b))
                $fatal(1,"Custom %h %h: got %024h expected %024h",a,b,dut.result,outer(a,b));
            // Holding a button through completion must not retrigger.
            cycles(12);
            if (led[12] !== 1'b0) $fatal(1,"Held button retriggered");
            btnC=0; cycles(12);
        end
    endtask
    task automatic reset_board;
        begin
            btnU=1; cycles(12); btnU=0; cycles(12);
        end
    endtask

    initial begin
        cycles(15);
        wait_idle();
        if (led[15] !== 1'b1 || observed_cases != 6)
            $fatal(1,"Automatic tests did not complete");
        $display("PASS six automatic test cases");

        // 256 custom transactions, each with four signed products. The
        // high lane pair exhaustively covers all 16 x 16 operand values.
        // Other lanes vary independently with complements and offsets.
        for (i=0; i<16; i=i+1) begin
            for (j=0; j<16; j=j+1) begin
                r = {i[3:0], (~i[3:0])};
                c[7:4] = j[3:0];
                c[3:0] = j[3:0] + 4'd5;
                custom(r,c);
            end
        end
        if (custom_runs != 256) $fatal(1,"Unexpected custom run count %0d",custom_runs);
        $display("PASS 256 custom transactions (1024 products)");

        // Check the physical LED byte mapping and page wraparound.
        base_result=dut.result;
        for (k=0;k<12;k=k+1) begin
            if (led[11:8] !== k[3:0] || led[7:0] !== base_result[8*k+:8])
                $fatal(1,"Page %0d mismatch: %h",k,led);
            btnL=1; cycles(12); btnL=0; cycles(12);
        end
        if (led[11:8] !== 4'd0) $fatal(1,"Page did not wrap");
        $display("PASS result-byte display and page wrap");

        // Force a protocol error in simulation only: a missing dump marker
        // must time out and light FAIL rather than deadlock or falsely pass.
        reset_board();
        force dut.uo = 8'h00;
        cycles(150);
        if (led[14] !== 1'b1 || led[15] !== 1'b0 || led[13] !== 1'b0)
            $fatal(1,"Missing stream failed to raise FAIL");
        release dut.uo;
        observed_cases=0;
        reset_board();
        wait_idle();
        if (led[15] !== 1'b1 || observed_cases != 6)
            $fatal(1,"Reset did not recover from fault");
        $display("PASS protocol timeout and reset recovery");
        $display("POLITE_FPGA_TESTS_PASSED");
        $finish;
    end
    initial begin
        #5000000;
        $fatal(1,"Global simulation watchdog expired");
    end
endmodule
`default_nettype wire
