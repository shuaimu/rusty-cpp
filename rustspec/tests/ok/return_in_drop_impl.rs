struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct S {
    n: i32,
    d: D,
}

impl Drop for S {
    fn drop(&mut self) {
        if self.n > 0 {
            println!("{}", 100);
            return;
        }
        println!("{}", 200);
    }
}

fn main() {
    let a = S { n: 1, d: D { id: 1 } };
    let b = S { n: 0, d: D { id: 2 } };
}
