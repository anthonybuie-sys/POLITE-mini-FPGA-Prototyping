`timescale 1ns/1ps
`default_nettype none

// FPGA-only harness. The ASIC RTL is instantiated unchanged.
module basys3_top #(
    parameter integer DEBOUNCE_CYCLES = 1_000_000 // 10 ms at 100 MHz
) (
    input  wire        clk,
    input  wire        btnU, // reset and rerun automatic tests
    input  wire        btnC, // run a custom outer product when idle
    input  wire        btnL, // advance displayed result byte
    input  wire [15:0] sw,
    output wire [15:0] led
);
    // FPGA configuration initializes these registers. Reset is synchronous
    // to the board clock; assertion/release at the core comes from one FF.
    (* ASYNC_REG = "TRUE" *) reg [1:0] reset_sync = 2'b11;
    reg [3:0] reset_pipe = 4'hF;
    always @(posedge clk) begin
        reset_sync <= {reset_sync[0], btnU};
        if (reset_sync[1]) reset_pipe <= 4'hF;
        else reset_pipe <= {reset_pipe[2:0], 1'b0};
    end
    wire reset = reset_pipe[3];

    (* ASYNC_REG = "TRUE" *) reg [15:0] sw_meta = 16'h0, sw_sync = 16'h0;
    always @(posedge clk) begin
        sw_meta <= sw;
        sw_sync <= sw_meta;
    end
    wire custom_press, page_press;
    polite_button #(.STABLE_CYCLES(DEBOUNCE_CYCLES)) u_custom_button (
        .clk(clk), .reset(reset), .button(btnC), .press(custom_press));
    polite_button #(.STABLE_CYCLES(DEBOUNCE_CYCLES)) u_page_button (
        .clk(clk), .reset(reset), .button(btnL), .press(page_press));

    localparam [3:0] ST_RESET=0, ST_SEND=1, ST_FIRST=2,
                     ST_CAPTURE=3, ST_TAIL=4, ST_EVAL=5,
                     ST_IDLE=6, ST_FAIL=7;
    localparam [2:0] LAST_CASE = 3'd5;
    reg [3:0] state = ST_RESET;
    reg [2:0] case_id;
    reg [4:0] slot;
    reg [4:0] nib_index;
    reg [4:0] wait_count;
    reg skip_sample;
    reg [7:0] last_byte;
    reg [95:0] result;
    reg [3:0] page;
    reg test_pass, test_fail, result_valid;
    reg custom_mode;
    reg [7:0] custom_rows, custom_cols;
    reg core_rst_n = 1'b0;
    reg [7:0] instruction, data;
    wire [7:0] uo, uio_out, uio_oe;

    tt_um_polite_mini #(.HAS_OUTBUF(1'b1)) u_core (
        .clk(clk), .rst_n(core_rst_n), .ena(1'b1),
        .ui_in(data), .uio_in(instruction), .uo_out(uo),
        .uio_out(uio_out), .uio_oe(uio_oe)
    );

    // Values below are ordered exactly as the external dump protocol:
    // result[23:0] = high row * high column, then high*low, low*high, low*low.
    // Nibbles within each 24-bit accumulator arrive least-significant first.
    function automatic [95:0] expected(input [2:0] id);
        case (id)
            3'd0: expected = {24'd8, 24'd6, 24'd4, 24'd3};
            3'd1: expected = {24'd16,24'd12,24'd8, 24'd6};
            3'd2: expected = {24'hFFFFF7,24'd12,24'd6,24'hFFFFF8};
            3'd3: expected = 96'd0;
            3'd4: expected = {24'd49,24'hFFFFC8,24'hFFFFC8,24'd64};
            3'd5: expected = {24'hFFFFFF,24'd18,24'd10,24'hFFFFFB};
            default: expected = 96'd0;
        endcase
    endfunction

    // One command per selected cycle; all other cycles send NOP. This
    // deliberately leaves time for the ASIC pad and MAC pipelines to drain.
    always @* begin
        instruction = 8'h00;
        data = 8'h00;
        if (state == ST_SEND) begin
            case (slot)
                5'd0: begin
                    instruction = 8'h10;
                    if (custom_mode) data = custom_rows;
                    else if (case_id == 3'd2) data = 8'hE3;
                    else if (case_id == 3'd4) data = 8'h87;
                    else data = 8'h12;
                end
                5'd2: begin
                    instruction = 8'h20;
                    if (custom_mode) data = custom_cols;
                    else if (case_id == 3'd2) data = 8'h4D;
                    else if (case_id == 3'd4) data = 8'h87;
                    else data = 8'h34;
                end
                5'd4: if (!custom_mode && (case_id == 3'd1 || case_id == 3'd5)) begin
                    instruction = 8'h10;
                    data = (case_id == 3'd5) ? 8'hE3 : 8'h12;
                end
                5'd6: if (!custom_mode) begin
                    if (case_id == 3'd1 || case_id == 3'd5) begin
                        instruction = 8'h20;
                        data = (case_id == 3'd5) ? 8'h4D : 8'h34;
                    end else if (case_id == 3'd3) instruction = 8'h58;
                end
                5'd12: instruction = 8'h30;
                default: begin end
            endcase
        end
    end

    wire busy = (state != ST_IDLE) && (state != ST_FAIL);
    assign led[7:0] = result[8*page +: 8];
    assign led[11:8] = page;
    assign led[12] = busy;
    assign led[13] = result_valid;
    assign led[14] = test_fail;
    assign led[15] = test_pass;

    // The output pad changes on alternate enabled clock edges. After the
    // first marker, capture EVERY SECOND sample, even if successive nibbles
    // are identical. Verify the repeated byte and the end of the stream.
    always @(posedge clk) begin
        if (reset) begin
            state <= ST_RESET;
            case_id <= 0;
            slot <= 0;
            nib_index <= 0;
            wait_count <= 0;
            skip_sample <= 0;
            last_byte <= 0;
            result <= 0;
            page <= 0;
            test_pass <= 0;
            test_fail <= 0;
            result_valid <= 0;
            custom_mode <= 0;
            custom_rows <= 0;
            custom_cols <= 0;
            core_rst_n <= 0;
        end else begin
            // Both unused bidirectional outputs must remain hardwired low.
            if (core_rst_n && (uio_oe != 8'h00 || uio_out != 8'h00)) begin
                state <= ST_FAIL;
                test_pass <= 0;
                test_fail <= 1;
                result_valid <= 0;
            end else case (state)
                ST_RESET: begin
                    core_rst_n <= 0;
                    result <= 0;
                    result_valid <= 0;
                    page <= 0;
                    nib_index <= 0;
                    wait_count <= 0;
                    skip_sample <= 0;
                    if (slot == 5'd4) begin
                        core_rst_n <= 1;
                        slot <= 0;
                        state <= ST_SEND;
                    end else slot <= slot + 1'b1;
                end
                ST_SEND: begin
                    if (uo != 8'h00) state <= ST_FAIL;
                    else if (slot == 5'd12) begin
                        wait_count <= 0;
                        state <= ST_FIRST;
                    end else slot <= slot + 1'b1;
                end
                ST_FIRST: begin
                    if (uo[6]) begin
                        if (uo[7:4] != 4'b0100) state <= ST_FAIL;
                        else begin
                            result[3:0] <= uo[3:0];
                            last_byte <= uo;
                            nib_index <= 1;
                            skip_sample <= 1;
                            state <= ST_CAPTURE;
                        end
                    end else if (uo != 8'h00 || wait_count == 5'd15)
                        state <= ST_FAIL;
                    else wait_count <= wait_count + 1'b1;
                end
                ST_CAPTURE: begin
                    if (uo[7:4] != 4'b0100) state <= ST_FAIL;
                    else if (skip_sample) begin
                        if (uo != last_byte) state <= ST_FAIL;
                        else skip_sample <= 0;
                    end else begin
                        result[4*nib_index +: 4] <= uo[3:0];
                        last_byte <= uo;
                        skip_sample <= 1;
                        if (nib_index == 5'd23) state <= ST_TAIL;
                        else nib_index <= nib_index + 1'b1;
                    end
                end
                ST_TAIL: begin
                    // The last nibble must also occupy two samples. Then idle.
                    if (skip_sample) begin
                        if (uo != last_byte) state <= ST_FAIL;
                        else skip_sample <= 0;
                    end else if (uo != 8'h00) state <= ST_FAIL;
                    else state <= ST_EVAL;
                end
                ST_EVAL: begin
                    if (!custom_mode && result != expected(case_id)) state <= ST_FAIL;
                    else if (custom_mode || case_id == LAST_CASE) begin
                        if (!custom_mode) test_pass <= 1;
                        result_valid <= 1;
                        state <= ST_IDLE;
                    end else begin
                        case_id <= case_id + 1'b1;
                        slot <= 0;
                        core_rst_n <= 0;
                        state <= ST_RESET;
                    end
                end
                ST_IDLE: begin
                    if (custom_press) begin
                        // Snapshot the synchronized switches only on a
                        // debounced press. Each custom run starts from zero.
                        custom_rows <= sw_sync[15:8];
                        custom_cols <= sw_sync[7:0];
                        custom_mode <= 1;
                        result_valid <= 0;
                        core_rst_n <= 0;
                        slot <= 0;
                        page <= 0;
                        state <= ST_RESET;
                    end else if (page_press)
                        page <= (page == 4'd11) ? 4'd0 : page + 1'b1;
                end
                ST_FAIL: begin
                    test_pass <= 0;
                    test_fail <= 1;
                    result_valid <= 0;
                    core_rst_n <= 0;
                    // Keep the partial result available for diagnosis.
                    if (page_press) page <= (page == 4'd11) ? 4'd0 : page + 1'b1;
                end
                default: state <= ST_FAIL;
            endcase
        end
    end
endmodule

// Synchronize a mechanical button, require a stable level for STABLE_CYCLES,
// and emit exactly one pulse per press. No fabric-generated clocks.
module polite_button #(
    parameter integer STABLE_CYCLES = 1_000_000
) (
    input wire clk, reset, button,
    output reg press
);
    localparam integer CW = STABLE_CYCLES > 1 ? $clog2(STABLE_CYCLES) : 1;
    localparam [CW-1:0] LIMIT = CW'(STABLE_CYCLES-1);
    (* ASYNC_REG = "TRUE" *) reg [1:0] sync = 2'b00;
    reg stable;
    reg [CW-1:0] count;
    always @(posedge clk) begin
        sync <= {sync[0], button};
        if (reset) begin
            stable <= 0;
            count <= 0;
            press <= 0;
        end else begin
            press <= 0;
            if (sync[1] == stable) count <= 0;
            else if (count == LIMIT) begin
                count <= 0;
                stable <= sync[1];
                press <= sync[1];
            end else count <= count + 1'b1;
        end
    end
endmodule
`default_nettype wire
