---
title: Kickoff
date: 2026-12-01
summary: What I'm building and why.
# Remove the next line (or set it to false) when this entry is ready to go live.
draft: true
---

*This is a writing template. Replace it with your first entry, delete the
`draft: true` line above, and run `./blog publish`.*

## Images

Drop images into this folder (`content/posts/dendrite-accelerator/2026-12-01-kickoff/`).
Reference one inline with a caption:

```markdown
![Block diagram of the dendrite unit](block-diagram.png)
```

Several image lines in a row become a side-by-side grid. Any image in the
folder that you *don't* reference is added to a gallery at the bottom, and
other files (`.pdf`, `.csv`, `.v`, `.vcd`, …) are listed as downloads.

## Math

Inline math like $y = \sigma\left(W x + \sum_{d} D_d x\right)$ and display math:

$$
\hat{y}_i = \sum_{j=1}^{N} w_{ij} x_j + \sum_{k=1}^{K} \alpha_{ik} \, g\!\left(\sum_j v_{kj} x_j\right)
$$

## Code

```verilog
module mac #(parameter W = 8) (
  input  logic clk,
  input  logic signed [W-1:0] a, b,
  output logic signed [2*W+3:0] acc
);
  always_ff @(posedge clk) acc <= acc + a * b;
endmodule
```

## Tables

| Block        | LUTs | FFs | DSPs | Fmax (MHz) |
|:-------------|-----:|----:|-----:|-----------:|
| MAC array    |    — |   — |    — |          — |
| Dendrite unit|    — |   — |    — |          — |

## Timestamps

Last bitstream built at {{time='12/1/26 12:41AM'}}; each reader sees that in
their own timezone (hover to see yours).

## Checklists

- [x] Pick a target board
- [ ] Baseline model trained
- [ ] First RTL in simulation
