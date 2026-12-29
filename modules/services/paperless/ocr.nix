{
  lib,
  fetchurl,
  fetchFromGitHub,
  linkFarm,
}:
let
  model =
    path: hash:
    lib.nameValuePair (baseNameOf path) (fetchurl {
      url = "https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/v3.10.0/onnx/${path}";
      inherit hash;
    });
in
{
  # everything has to be here, ocrmypdf downloads whatever is missing
  models = linkFarm "paperless-ocr-models" (
    lib.listToAttrs [
      (model "PP-OCRv6/det/PP-OCRv6_det_small.onnx" "sha256-CQ8Eq82dmnSYvE6/Z35Mub3OH+QZfdt+Up8e9E4f+U8=")
      (model "PP-OCRv6/rec/PP-OCRv6_rec_small.onnx" "sha256-bzJyRrUDiPPBdq4wS9lXZ+ptwMmukhU++MviELPBSIQ=")
      (model "PP-OCRv5/rec/cyrillic_PP-OCRv5_rec_mobile.onnx" "sha256-kPdhtL/M4MjFYcDLXIh7CXHT7AHDIWS99zdKNbCYJxE=")
    ]
    // {
      "PP-LCNet_x1_0_doc_ori.onnx" = fetchurl {
        url = "https://huggingface.co/PaddlePaddle/PP-LCNet_x1_0_doc_ori_onnx/resolve/7330ab7039123e46af2dc03154b9969aa412c61d/inference.onnx";
        hash = "sha256-r5oKTzF/8HCc51IGeAf4GcsV2IP47K2J8o3xxu4tnJI=";
      };
    }
  );

  pythonOverrides = final: prev: {
    # TODO: drop once nixpkgs has >= 3.10, ocrmypdf needs it
    rapidocr = prev.rapidocr.overridePythonAttrs rec {
      version = "3.10.1";
      src = fetchFromGitHub {
        owner = "RapidAI";
        repo = "RapidOCR";
        tag = "v${version}";
        hash = "sha256-NAvAFoWzvzN2ifCoJTpjDmA6V88k8BqLudEQSAdqI4U=";
      };
      sourceRoot = "${src.name}/python";
      env.SETUPTOOLS_SCM_PRETEND_VERSION = version;
      # provided by opencv-python
      pythonRemoveDeps = [ "opencv-python-headless" ];
    };
    ocrmypdf = prev.ocrmypdf.overridePythonAttrs (old: {
      dependencies = old.dependencies ++ [
        final.rapidocr
        final.onnxruntime
      ];
      doCheck = false;
    });
  };
}
