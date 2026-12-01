---
title: "(D)endrite (G)rowth (U)nit"
summary: Live progress log for the Dendrite Growth Unit (DGU), a custom FPGA block for on-device continual learning.
# display: list  → this page lists entries (default)
# display: full  → every entry shown inline, as one long page
display: list
# order: newest-first (default) or oldest-first
order: newest-first
---

# Overview

The **(D)endrite (G)rowth (U)nit** is a custom FPGA block for on-device
continual learning using around [PerforatedAI-style](https://www.perforatedai.com/) artificial dendrites.

To be more specific, the DGU will allow small neural networks to keep learning after deployment by growing new dendrites on the chip itself. A [RP2350 microcontroller](https://www.technologicalarts.com/products/purdue-university-ece362-proton4) will send labeled samples to the DGU (through UART), which will be running on a [Tang Primer 25k](https://www.amazon.com/Tang-Primer-25K-FPGA-RISCV/dp/B0CNW7MK12?crid=1O47AH8LHUYH9&dib=eyJ2IjoiMSJ9.pQnTAog3qwa9relxYYjBWR1VyAO-kK5YuaIm52QmK4hJ7wtrFC5KXBc2yr5vF5OCPaPqEuEnWSYyN9NnY8IZRdqZCgTDe5XCTZRJOb0z7M4pGxlc38ioftAS8lxmYy85cRXEBgzJpRzjJqvdQOHbqKWC7DlWckwmFspZ1jVRLutCoL5ZhRcyoKs-UCirKEq1T9etOWNBapyAHLj6E3fdAEP6iSsubQYAZa5SkdH1i9E8yAk23V-zamy7UuXc3TiKgrOonKO3TRQex03lgG74MWWx3mkayHL3aBnucxgtk7E.W3_8A4e_R6Fxstn-xU1cNLk-XVkO_gm3CI6CNQzYpFE&dib_tag=se&keywords=tang%2Bprimer%2B25k&qid=1796105264&sprefix=tang%2Bprimer%2B%2Caps%2C143&sr=8-1&th=1). I will use a [INA219 Current Sensor](https://www.amazon.com/gp/product/B09CBSLXN7?ref=ppx_pt2_dt_b_prod_image) to log the board's power usage. 

At minimum, by end-of-day Friday, December 11th, I want to deploy a toy MLP to classify which 2d quadrant a point belongs to. After training the model, I want to deploy the model to the DGU and introduce an edge-case not seen in the training dataset. The DGU should start training candidates dendrites to improve the model's accuracy on the edge-case while retaining the same accuracy for all the old labels.


**Code:** [github.com/VG-Fish/DGU](https://github.com/VG-Fish/DGU)


**Background reading** (PDFs in the repo's
[`papers/`](https://github.com/VG-Fish/DGU/tree/main/papers) folder):

- The Cascade-Correlation Learning Architecture (NIPS 1989)
- Perforated Backpropagation
- Power-efficient neural network with artificial dendrites
- Quantization and Training of Neural Networks for Efficient Integer-Arithmetic-Only Inference


