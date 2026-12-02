# LeNet-5 fixture

A frozen copy of the quantized LeNet-5 export, so `make vectors` can build the real
network cases (`vectors/net_lenet5/`) on a fresh clone without PyTorch or MNIST.

- `model.json`, `layer_XX_{weight,bias}.hex`: from `python3 sw/py/train.py --model lenet5`
  (seed 1, 3 epochs; 98.46% INT8 accuracy, see `results/accuracy_lenet5.md`).
  Same files as `build/quantized/lenet5/`.
- `test_images.npz`: the first 4 MNIST test images (`x` float [4,1,28,28], `y` labels 7 2 1 0)
  from `build/models/lenet5_test.npz`.

`make vectors` runs the network cases with **batch 1** (`--n-images 1`, see results/log.md):
batch 4 makes conv1 M = 2304, more than the 1024 accumulator rows and the 4096-word X buffer.

To refresh after retraining: `make train MODEL=lenet5`, then copy `build/quantized/lenet5/*`
here and re-save the first 4 images of `build/models/lenet5_test.npz` as `test_images.npz`.
