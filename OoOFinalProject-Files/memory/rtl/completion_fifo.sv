import rv32_ooo_pkg::*;

module completion_fifo #(
    parameter int DEPTH = 4
)(
    input logic clk,
    input logic rst_n,

    input logic write_val,
    input execution_result_t write_data,
    output logic write_ready,

    output logic read_val,
    output execution_result_t read_data,
    input logic read_ready,

    input logic br_resolve_valid,
    input logic br_mispredict
);

localparam int COUNT_BITS = $clog2(DEPTH + 1);

execution_result_t fifo [0:DEPTH-1];
execution_result_t fifo_d [0:DEPTH-1];

logic [COUNT_BITS-1:0] count, count_d;
logic br_squash, br_correct;
logic read_fire, write_fire;

assign br_squash = br_resolve_valid && br_mispredict;
assign br_correct = br_resolve_valid && !br_mispredict;

// stall transfers during a misprediction cycle
assign read_val = (count != 0) && !br_squash;
assign read_data = read_val ? fifo[0] : '0;
assign read_fire = read_val && read_ready;
assign write_ready = !br_squash && ((count < COUNT_BITS'(DEPTH)) || read_fire);
assign write_fire = write_val && write_ready;

always_comb begin
    count_d = '0;
    for (int i = 0; i < DEPTH; i++) begin
        fifo_d[i] = '0;
    end

    // Preserve surviving entries in FIFO order
    for (int i = 0; i < DEPTH; i++) begin
        if (i < int'(count)) begin
            // Skip consumed or squashed entries
            if (!(read_fire && i == 0) && !(br_squash && fifo[i].under_unresolved_branch)) begin
                fifo_d[int'(count_d)] = fifo[i];
                if (br_correct) begin
                    fifo_d[int'(count_d)].under_unresolved_branch = 1'b0;
                end

                count_d = count_d + 1'b1;
            end
        end
    end

    // Append incoming completion
    if (write_fire) begin
        fifo_d[int'(count_d)] = write_data;
        if (br_correct) begin
            fifo_d[int'(count_d)].under_unresolved_branch = 1'b0;
        end

        count_d = count_d + 1'b1;
    end
end

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        count <= '0;
    end else begin
        count <= count_d;
        for (int i = 0; i < DEPTH; i++) begin
            fifo[i] <= fifo_d[i];
        end
    end
end

endmodule