struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct W {
    k: i32,
}

impl Drop for W {
    fn drop(&mut self) {
        let t = D { id: self.k * 10 };
        println!("{}", self.k);
    }
}

// A Drop impl's own locals are dropped at its end.
fn main() {
    let w = W { k: 1 };
    let v = W { k: 2 };
}
