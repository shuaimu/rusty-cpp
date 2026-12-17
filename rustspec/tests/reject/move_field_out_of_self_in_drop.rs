struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct W {
    d: D,
}

impl Drop for W {
    fn drop(&mut self) {
        let x = self.d;
    }
}

fn main() {
    let w = W { d: D { id: 1 } };
}
