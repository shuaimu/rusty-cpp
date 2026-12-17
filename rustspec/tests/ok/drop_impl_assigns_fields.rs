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
    n: i32,
}

impl Drop for W {
    fn drop(&mut self) {
        self.d = D { id: 50 };
        self.n = 3;
        println!("{}", self.n);
    }
}

fn main() {
    let w = W { d: D { id: 1 }, n: 0 };
}
